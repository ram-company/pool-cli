# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#   "torch>=2.7,<2.8",
#   "coremltools>=9.0",
#   "transformers>=4.57",
#   "huggingface_hub>=0.34",
#   "tokenizers>=0.21",
#   "numpy>=2.0,<2.4",
#   "pillow>=11.0",
#   "scikit-learn>=1.5",
#   "kmeans1d>=0.5",
# ]
#
# [tool.uv]
# exclude-newer = "2026-11-17T00:00:00Z"
# ///
"""Meta MetaCLIP 2 (worldwide) to Core ML for `pool`.

Licence: CC BY-NC 4.0 (non-commercial use only).
Weights: https://huggingface.co/facebook/metaclip-2-worldwide-b16
"""

import os

os.environ.setdefault("TQDM_DISABLE", "1")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
os.environ.setdefault("TRANSFORMERS_VERBOSITY", "error")

import argparse
import json
import logging
import shutil
import sys
import warnings
from pathlib import Path

warnings.filterwarnings("ignore")
logging.disable(logging.WARNING)

MODELS = {
    "metaclip2-b16": {
        "hub": "facebook/metaclip-2-worldwide-b16",
        "revision": "8cc8591f32b43a809f3325192d3b77aa56968ddb",
        "name": "MetaCLIP 2 worldwide B/16",
    },
}

LICENSE = "CC BY-NC 4.0: non-commercial use only"
TOKENIZER_FILES = ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "sentencepiece.bpe.model")
PARITY_TEXTS = ["a dog on a beach", "собака на пляже", "two people at a table with food", "a screenshot of a chat"]
BATCH = 8
MIN_COSINE = 0.99
IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png", ".heic", ".tif", ".tiff", ".bmp", ".webp"}


def step(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


class Failure(Exception):
    pass


def load_model(spec):
    import torch
    from transformers import CLIPImageProcessor, MetaClip2Model
    from transformers.utils import logging as transformers_logging

    transformers_logging.disable_progress_bar()
    torch.set_grad_enabled(False)
    model = MetaClip2Model.from_pretrained(
        spec["hub"], revision=spec["revision"], use_safetensors=True, torch_dtype=torch.float32, attn_implementation="eager").eval()
    return model, CLIPImageProcessor.from_pretrained(spec["hub"], revision=spec["revision"])


def wrappers(model, processor):
    import copy

    import torch
    import torch.nn.functional as F

    mean = torch.tensor(processor.image_mean, dtype=torch.float32).view(1, 3, 1, 1)
    std = torch.tensor(processor.image_std, dtype=torch.float32).view(1, 3, 1, 1)

    class Image(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.vision = model.vision_model
            self.projection = model.visual_projection
            self.register_buffer("scale", 1.0 / (255.0 * std))
            self.register_buffer("shift", -mean / std)

        def forward(self, pixels):
            pooled = self.vision(pixel_values=pixels * self.scale + self.shift).pooler_output
            return F.normalize(self.projection(pooled), dim=-1)

    def clone(module):
        copied = copy.copy(module)
        copied._modules = dict(module._modules)
        return copied

    class Rows(torch.nn.Module):
        """Stands where the token table was and hands back the rows the caller looked up."""

        def forward(self, ids):
            return self.rows

    class Text(torch.nn.Module):
        """Takes token rows from outside: the 900k-token table lives in its own memory-mapped file, as in
        Pool's SigLIP 2 export, so loading the text model never pages in hundreds of megabytes. The ids
        still come in, only to find the end token the model pools at."""

        def __init__(self):
            super().__init__()
            self.rows = Rows()
            self.text = clone(model.text_model)
            self.text.embeddings = clone(model.text_model.embeddings)
            self.text.embeddings.token_embedding = self.rows
            self.projection = model.text_projection

        def forward(self, inputs_embeds, input_ids):
            self.rows.rows = inputs_embeds
            pooled = self.text(input_ids=input_ids.long()).pooler_output
            return F.normalize(self.projection(pooled), dim=-1)

    return Image().eval(), Text().eval()


def convert(module, examples: dict):
    import coremltools as ct
    import numpy as np
    import torch

    traced = torch.jit.trace(module, tuple(examples.values()), check_trace=False)
    return ct.convert(
        traced,
        inputs=[
            ct.TensorType(name=name, shape=tuple(example.shape), dtype=np.float32 if example.dtype == torch.float32 else np.int32)
            for name, example in examples.items()
        ],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
    )


def palettize(mlmodel):
    """Palettizes the linear layers only. The stride-16 patch embedding stays float16, because the Neural Engine
    barely runs strided convs with palettized weights; the causal mask and position tables stay as they are."""
    import coremltools as ct

    config = ct.optimize.coreml.OptimizationConfig(
        op_type_configs={"linear": ct.optimize.coreml.OpPalettizerConfig(mode="kmeans", nbits=8)},
    )
    return ct.optimize.coreml.palettize_weights(mlmodel, config)


class TokenTable:
    """The token embedding table as int8 rows with one scale per row, written beside the models."""

    FILE, SCALES = "token-table.bin", "token-scales.bin"

    def __init__(self, weight, out: Path):
        import numpy as np

        self.width = weight.shape[1]
        self.scales = np.empty(weight.shape[0], dtype="<f4")
        with open(out / self.FILE, "wb") as file:
            for start in range(0, weight.shape[0], 65536):
                block = weight[start:start + 65536].detach().numpy()
                scale = np.abs(block).max(axis=1) / 127.0
                scale[scale == 0] = 1.0
                self.scales[start:start + 65536] = scale
                np.clip(np.rint(block / scale[:, None]), -127, 127).astype(np.int8).tofile(file)
        self.scales.tofile(out / self.SCALES)
        self.rows = np.memmap(out / self.FILE, dtype=np.int8, mode="r", shape=tuple(weight.shape))

    def lookup(self, ids):
        """What Swift feeds the text model: each id's row widened by its scale, as [1, tokens, width]."""
        import numpy as np

        index = np.asarray(ids)
        return (self.rows[index].astype(np.float32) * self.scales[index][:, None])[None]


TOKENIZER_TESTS = [
    "a dog on a beach", "A Dog on a Beach!", "two people at a table with food", "a screenshot of a chat",
    "sunset over the city, 2024", "it's a boy's bike", "price: $19.99 (20% off)", "e-mail me@example.com", "co-op self-check",
    "  spaces   and\ttabs  ", "UPPER lower MiXeD", "naïve café déjà vu", "résumé", "3 cats & 2 dogs", "#hashtag @mention",
    "собака на пляже", "Закат над городом", "друзья на вечеринке", "ёжик в тумане", "Привет, мир!",
    "ძაღლი სანაპიროზე", "თბილისი ღამით", "kedi kanepede uyuyor", "İstanbul'da gün batımı", "ışık ve gölge",
    "un perro en la playa", "niño comiendo helado", "ein Hund am Strand", "Straße im Regen", "über den Wolken",
    "un chien sur la plage", "ça va très bien", "um cachorro na praia", "pão de queijo", "un cane sulla spiaggia",
    "een hond op het strand", "pies na plaży", "żółw w wodzie", "pes na pláži", "hund på stranden",
    "σκύλος στην παραλία", "כלב על החוף", "كلب على الشاطئ", "سگ در ساحل", "समुद्र तट पर कुत्ता",
    "ชายหาดตอนพระอาทิตย์ตก", "海滩上的狗", "海邊的狗", "ビーチの犬", "犬が走っている", "해변의 개", "con chó trên bãi biển",
    "anjing di pantai", "mbwa ufukweni", "Ｆｕｌｌ　ｗｉｄｔｈ", "①②③ ½ ™", "emoji 🐶 on 🏖️", "…and—then–what?", "x" * 40,
    "antidisestablishmentarianism", "supercalifragilisticexpialidocious", "", "a",
]


def write_unigram_table(tokenizer_json: Path, out: Path):
    """The vocabulary sorted by bytes for Swift's table-backed tokenizer, which memory-maps it: SentencePiece
    takes 0.9 s to load these 900k pieces in every process, and the tokenizer.json form 0.85 s."""
    import struct

    model = json.loads(tokenizer_json.read_text())["model"]
    if model["type"] != "Unigram":
        return None
    unknown = model["unk_id"]
    pieces = sorted((piece.encode(), index, score) for index, (piece, score) in enumerate(model["vocab"]) if index > unknown)
    blob, offsets = bytearray(), [0]
    for piece, _, _ in pieces:
        blob += piece
        offsets.append(len(blob))
    lowest = min(score for _, score in model["vocab"])
    with open(out / "pieces.bin", "wb") as file:
        file.write(struct.pack("<IIfI", len(pieces), max(len(piece) for piece, _, _ in pieces), lowest - 10.0, 0))
        file.write(struct.pack(f"<{len(offsets)}I", *offsets))
        file.write(struct.pack(f"<{len(pieces)}I", *(index for _, index, _ in pieces)))
        file.write(struct.pack(f"<{len(pieces)}f", *(score for _, _, score in pieces)))
        file.write(blob)
    return unknown


def write_tokenizer_tests(tokenizer_json: Path, out: Path) -> None:
    """What the model's own tokenizer gives each test text; the install uses the fast tokenizer only if it agrees on all."""
    from tokenizers import Tokenizer

    tokenizer = Tokenizer.from_file(str(tokenizer_json))
    tokenizer.no_padding()
    tokenizer.no_truncation()
    tests = [{"text": text, "ids": tokenizer.encode(text).ids} for text in TOKENIZER_TESTS]
    (out / "tokenizer-tests.json").write_text(json.dumps(tests, ensure_ascii=False) + "\n")


def encode_ids(tokenizer_json: Path, texts, context_length: int, pad_id: int, eos_id: int):
    from tokenizers import Tokenizer

    tokenizer = Tokenizer.from_file(str(tokenizer_json))
    tokenizer.no_padding()
    tokenizer.no_truncation()
    rows = []
    for text in texts:
        ids = tokenizer.encode(text).ids
        if len(ids) > context_length:
            ids = ids[: context_length - 1] + [eos_id]
        rows.append(ids + [pad_id] * (context_length - len(ids)))
    return rows


def sample_images(samples: Path | None, out: Path, size: int):
    import numpy as np
    from PIL import Image, ImageOps

    folder = out / "parity-images"
    folder.mkdir(exist_ok=True)
    if samples is not None:
        files = sorted(p for p in samples.iterdir() if p.suffix.lower() in IMAGE_SUFFIXES)[:BATCH]
        if len(files) < BATCH:
            raise Failure(f"--samples needs at least {BATCH} images, found {len(files)}")
        # Saved upright and untagged, so the installed folder can check itself without EXIF or colour profiles.
        result = []
        for p in files:
            name = f"parity-images/{p.stem}.png"
            ImageOps.exif_transpose(Image.open(p)).convert("RGB").save(out / name)
            result.append((name, out / name))
        return result
    rng = np.random.default_rng(7)
    result = []
    for index in range(BATCH):
        h, w = int(rng.integers(size, size * 3)), int(rng.integers(size, size * 3))
        y, x = np.mgrid[0:h, 0:w]
        base = rng.uniform(0, 255, 3)
        pixels = np.stack([(base[c] + x * rng.uniform(-1, 1) + y * rng.uniform(-1, 1)) % 256 for c in range(3)], -1)
        pixels += rng.normal(0, 12, pixels.shape)
        name = f"parity-images/synthetic-{index}.png"
        Image.fromarray(pixels.clip(0, 255).astype(np.uint8)).save(out / name)
        result.append((name, out / name))
    return result


def open_rgb(path: Path):
    from PIL import Image, ImageOps

    return ImageOps.exif_transpose(Image.open(path)).convert("RGB")


def contract_pixels(image, size: int):
    import numpy as np
    from PIL import Image

    squashed = image.resize((size, size), Image.Resampling.BICUBIC)
    return np.asarray(squashed, dtype=np.float32).transpose(2, 0, 1)


def cosine(a, b) -> float:
    import numpy as np

    a, b = np.asarray(a, dtype=np.float64), np.asarray(b, dtype=np.float64)
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)))


class Parity:
    """PyTorch references for the parity texts and images, and Core ML comparisons against them."""

    def __init__(self, model, processor, image_module, table, out, samples, size, context_length, pad_id, eos_id):
        import numpy as np
        import torch

        self.table = table
        self.ids = encode_ids(out / "tokenizer.json", PARITY_TEXTS, context_length, pad_id, eos_id)
        self.text_torch = []
        for row in self.ids:
            tensor = torch.tensor([row], dtype=torch.int32)
            unmasked = model.text_projection(model.text_model(input_ids=tensor.long()).pooler_output)
            embedding = torch.nn.functional.normalize(unmasked, dim=-1)[0].numpy()
            mask = torch.tensor([[int(t != pad_id) for t in row]])
            masked = model.text_projection(model.text_model(input_ids=tensor.long(), attention_mask=mask).pooler_output)
            if cosine(embedding, masked[0].numpy()) < 0.9999:
                raise Failure("padding without an attention mask changes the text embedding")
            self.text_torch.append(embedding)

        self.images = sample_images(samples, out, size)
        opened = [open_rgb(path) for _, path in self.images]
        self.pixels = np.stack([contract_pixels(image, size) for image in opened])
        self.image_torch = image_module(torch.from_numpy(self.pixels)).numpy()
        official = processor(images=opened, return_tensors="pt")["pixel_values"]
        official_emb = model.visual_projection(model.vision_model(pixel_values=official).pooler_output).numpy()
        self.reference_cos = [cosine(a, b) for a, b in zip(self.image_torch, official_emb)]

    def text(self, path: Path):
        import coremltools as ct
        import numpy as np

        mlmodel = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE)
        core = [
            mlmodel.predict({"inputs_embeds": self.table.lookup(row), "input_ids": np.array([row], dtype=np.int32)})["embedding"][0]
            for row in self.ids
        ]
        return min(cosine(a, b) for a, b in zip(self.text_torch, core)), np.stack(core)

    def image(self, path: Path):
        import coremltools as ct

        mlmodel = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE)
        core = mlmodel.predict({"pixels": self.pixels})["embedding"]
        return min(cosine(a, b) for a, b in zip(self.image_torch, core)), core

    def write(self, path: Path) -> None:
        path.write_text(json.dumps({
            "texts": PARITY_TEXTS,
            "inputIDs": self.ids,
            "textEmbeddings": [v.astype(float).tolist() for v in self.text_torch],
            "images": [name for name, _ in self.images],
            "imageEmbeddings": [v.astype(float).tolist() for v in self.image_torch],
        }))


def save_checked(label: str, fp16, compress: bool, path: Path, measure):
    """Saves the palettized model when it keeps parity, else the float16 one; returns the kept cosine and output."""
    if compress:
        palettize(fp16).save(str(path))
        cos, output = measure(path)
        if cos >= MIN_COSINE:
            step(f"checking: {label} palettized cosine min {cos:.5f}")
            return cos, output
        step(f"checking: {label} palettized cosine min {cos:.5f} is below {MIN_COSINE}, keeping float16")
        shutil.rmtree(path)
    fp16.save(str(path))
    cos, output = measure(path)
    step(f"checking: {label} float16 cosine min {cos:.5f}")
    if cos < MIN_COSINE:
        raise Failure(f"Core ML {label} parity {cos:.5f} is below {MIN_COSINE}")
    return cos, output


def run(args) -> None:
    import numpy as np
    import torch
    from huggingface_hub import hf_hub_download

    spec = MODELS[args.model]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    compress = args.compression == "palettize"

    step("downloading")
    model, processor = load_model(spec)
    for name in TOKENIZER_FILES:
        shutil.copyfile(hf_hub_download(spec["hub"], name, revision=spec["revision"]), out / name)
    tokenizer_config = json.loads((out / "tokenizer_config.json").read_text())
    vocab = {token["content"]: int(index) for index, token in tokenizer_config["added_tokens_decoder"].items()}
    pad_id, eos_id = vocab[tokenizer_config["pad_token"]], vocab[tokenizer_config["eos_token"]]
    if eos_id != model.config.text_config.eos_token_id:
        raise Failure(f"tokenizer end token {eos_id} differs from the model's pooling token {model.config.text_config.eos_token_id}")
    size = model.config.vision_config.image_size
    context_length = model.config.text_config.max_position_embeddings
    image_module, text_module = wrappers(model, processor)

    unknown_id = write_unigram_table(out / "tokenizer.json", out)
    write_tokenizer_tests(out / "tokenizer.json", out)

    step("writing the token table")
    table = TokenTable(model.text_model.embeddings.token_embedding.weight, out)

    parity = Parity(model, processor, image_module, table, out,
                    Path(args.samples) if args.samples else None, size, context_length, pad_id, eos_id)

    step("converting image")
    image_fp16 = convert(image_module, {"pixels": torch.zeros(BATCH, 3, size, size)})

    step("converting text")
    text_fp16 = convert(text_module, {
        "inputs_embeds": torch.zeros(1, context_length, table.width),
        "input_ids": torch.zeros(1, context_length, dtype=torch.int32),
    })

    step("checking")
    _, text_core = save_checked("text", text_fp16, compress, out / "text.mlpackage", parity.text)
    _, image_core = save_checked("image", image_fp16, compress, out / "image.mlpackage", parity.image)
    step(f"checking: contract vs official preprocessing cosine min {min(parity.reference_cos):.4f} "
         f"mean {np.mean(parity.reference_cos):.4f}")
    for text, row in zip(PARITY_TEXTS, text_core @ image_core.T):
        step(f"checking: {text!r} -> {parity.images[int(row.argmax())][0]}")
    parity.write(out / "parity.json")

    (out / "pool-model.json").write_text(json.dumps({
        "format": "pool-model/1",
        "id": args.model,
        "name": spec["name"],
        "source": f"https://huggingface.co/{spec['hub']}",
        "license": LICENSE,
        "licenseURL": "https://creativecommons.org/licenses/by-nc/4.0/",
        "imageSize": size,
        "batchSize": BATCH,
        "dimension": model.config.projection_dim,
        "contextLength": context_length,
        "padTokenID": pad_id,
        "eosTokenID": eos_id,
        "attentionMask": False,
        "textPrefix": "",
        "textCleaning": "none",
        "crop": "squash",
        "resample": "bicubic",
        "sentencePiece": {"file": "sentencepiece.bpe.model", "offset": 1, "bosTokenID": 0, "unknownTokenID": 3},
        "tokenTable": {"file": TokenTable.FILE, "scales": TokenTable.SCALES, "width": table.width},
        "unigram": {"file": "pieces.bin", "tests": "tokenizer-tests.json", "bosTokenID": 0, "unknownTokenID": unknown_id},
    }, indent=2, ensure_ascii=False) + "\n")
    step("done")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True, choices=sorted(MODELS))
    parser.add_argument("--out", required=True)
    parser.add_argument("--samples", help=f"folder with at least {BATCH} photos for the parity check")
    parser.add_argument("--compression", choices=["palettize", "none"], default="palettize",
                        help="8-bit k-means palettized weights (kept only if parity holds) or plain float16")
    args = parser.parse_args()
    try:
        run(args)
    except Failure as error:
        step(f"failed: {error}")
        return 1
    except Exception as error:
        step(f"failed: {type(error).__name__}: {str(error).splitlines()[0] if str(error) else ''}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
