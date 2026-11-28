# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#   "torch>=2.7,<2.8",
#   "coremltools>=9.0",
#   "open_clip_torch>=4.2.1",
#   "timm>=1.0.31",
#   "transformers>=4.56",
#   "huggingface_hub>=0.34",
#   "tokenizers>=0.21",
#   "sentencepiece>=0.2",
#   "numpy>=2.0,<2.4",
#   "pillow>=11.0",
#   "scikit-learn>=1.5",
#   "kmeans1d>=0.5",
# ]
#
# [tool.uv]
# exclude-newer = "2026-11-17T00:00:00Z"
# ///
"""Google SigLIP 2 So400m/16 to Core ML for `pool`.

Licence: Apache 2.0.
Weights: https://huggingface.co/timm/ViT-SO400M-16-SigLIP2-256 and -384 (open_clip copies of
google/siglip2-so400m-patch16-256 and -384).
"""

import os

os.environ.setdefault("TQDM_DISABLE", "1")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")

import argparse
import gc
import json
import logging
import shutil
import sys
import warnings
from pathlib import Path

warnings.filterwarnings("ignore")
logging.disable(logging.WARNING)

MODELS = {
    "siglip2-so400m-256": {
        "arch": "ViT-SO400M-16-SigLIP2-256",
        "pretrained": "webli",
        "hub": "timm/ViT-SO400M-16-SigLIP2-256",
        "revision": "8b4c2efdfd48e0d72644df99ed5dc20c110fc352",
        "sentencepieceRepo": "google/siglip2-so400m-patch16-256",
        "sentencepieceRevision": "e8708ab72d125807e45b36fb7d4e0aacbb59f379",
        "name": "SigLIP 2 So400m/16 256",
        "source": "https://huggingface.co/google/siglip2-so400m-patch16-256",
        "licenseURL": "https://www.apache.org/licenses/LICENSE-2.0",
    },
    "siglip2-so400m-384": {
        "arch": "ViT-SO400M-16-SigLIP2-384",
        "pretrained": "webli",
        "hub": "timm/ViT-SO400M-16-SigLIP2-384",
        "revision": "fec784dabb3081a5f101fc74eefaf9d1ed08237b",
        "sentencepieceRepo": "google/siglip2-so400m-patch16-384",
        "sentencepieceRevision": "dd658faac399427308559e2c3ac1e99cbe43845d",
        "name": "SigLIP 2 So400m/16 384",
        "source": "https://huggingface.co/google/siglip2-so400m-patch16-384",
        "licenseURL": "https://www.apache.org/licenses/LICENSE-2.0",
    },
}

LICENSE = "Apache License 2.0"
TOKENIZER_FILES = ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json")
SENTENCEPIECE_FILE = "tokenizer.model"
UNKNOWN_ID = 3
PARITY_TEXTS = ["a dog on a beach", "собака на пляже", "two people at a table with food", "a screenshot of a chat"]
TOKENIZER_CHECK_TEXTS = PARITY_TEXTS + [
    "Hello, World! It's_me: a (very) long caption; " * 10,
    "Тбилиси, Грузия — старый город ночью!",
]
BATCH = 8
MIN_COSINE = 0.99
PATCH_MAX_ABS = 1e-4
PATCH_MIN_COSINE = 0.999999
IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png", ".heic", ".tif", ".tiff", ".bmp", ".webp"}


def step(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


class Failure(Exception):
    pass


def require_pinned(repo: str, revision: str) -> None:
    """open_clip fetches a repository's main branch. Stops unless that is the commit this converter was written against."""
    from huggingface_hub import constants

    ref = Path(constants.HF_HUB_CACHE) / f"models--{repo.replace('/', '--')}" / "refs" / "main"
    fetched = ref.read_text().strip() if ref.exists() else "nothing"
    if fetched != revision:
        raise Failure(f"{repo} changed on Hugging Face: this converter expects {revision[:12]}, the download is {fetched[:12]}")


def load_model(spec):
    import open_clip
    import torch

    torch.set_grad_enabled(False)
    model, _, preprocess = open_clip.create_model_and_transforms(spec["arch"], pretrained=spec["pretrained"])
    require_pinned(spec["hub"], spec["revision"])
    model.eval()
    if model.text.attn_mask is not None or model.text.use_pad_mask:
        raise Failure("this open_clip build masks SigLIP text; the converter expects no text mask")
    return model, preprocess, open_clip.get_tokenizer(spec["arch"])


def copy_tokenizer(spec, out: Path) -> None:
    from huggingface_hub import hf_hub_download

    for name in TOKENIZER_FILES:
        shutil.copyfile(hf_hub_download(spec["hub"], name, revision=spec["revision"]), out / name)
    shutil.copyfile(
        hf_hub_download(spec["sentencepieceRepo"], SENTENCEPIECE_FILE, revision=spec["sentencepieceRevision"]), out / SENTENCEPIECE_FILE)


def sentencepiece_ids(model: Path, clean, texts, context_length: int, pad_id: int, eos_id: int):
    """Token ids the way Swift builds them: SentencePiece pieces of the cleaned text, then eos."""
    import sentencepiece

    processor = sentencepiece.SentencePieceProcessor(model_file=str(model))
    if processor.unk_id() != UNKNOWN_ID or processor.eos_id() != eos_id:
        raise Failure(f"{model.name} has unk {processor.unk_id()} and eos {processor.eos_id()}, expected {UNKNOWN_ID} and {eos_id}")
    rows = []
    for text in texts:
        ids = processor.encode(clean(text))[: context_length - 1] + [eos_id]
        rows.append(ids + [pad_id] * (context_length - len(ids)))
    return rows


def attention_modules(model):
    from open_clip.transformer import Attention as TextAttention
    from timm.layers import Attention as VisionAttention
    from timm.layers import AttentionPoolLatent

    for module in model.modules():
        if isinstance(module, (VisionAttention, AttentionPoolLatent)):
            yield module, "fused_attn"
        elif isinstance(module, TextAttention):
            yield module, "use_sdpa"


def compare(label: str, expected, actual) -> None:
    e, a = expected.double().flatten(), actual.double().flatten()
    max_abs = float((e - a).abs().max())
    cos = float(e @ a / (e.norm() * a.norm() + 1e-12))
    if max_abs > PATCH_MAX_ABS or cos < PATCH_MIN_COSINE:
        raise Failure(f"{label} differs from PyTorch's: max_abs {max_abs:.2e}, cosine {cos:.9f}")


def use_explicit_attention(model) -> None:
    """Swap fused SDPA for matmul, softmax, matmul, the ops the Neural Engine runs natively."""
    modules = list(attention_modules(model))
    if not modules:
        raise Failure("found no attention layers to rewrite")
    for module, flag in modules:
        setattr(module, flag, False)


def use_sigmoid_gelu(model) -> None:
    """Write the vision tower's tanh GELU as x * sigmoid(2z), the same function.

    The Neural Engine's own gelu loses enough precision that So400m, which amplifies early error
    about fourfold per block, ends at image cosine 0.96; the sigmoid form keeps it above 0.997.
    """
    import torch

    class SigmoidGelu(torch.nn.Module):
        def forward(self, x):
            return x * torch.sigmoid(1.5957691216057308 * (x + 0.044715 * x * x * x))

    from timm.layers.activations import GELUTanh

    blocks = model.visual.trunk.blocks
    if not all(isinstance(block.mlp.act, GELUTanh) for block in blocks):
        raise Failure("expected tanh GELU in every vision block")
    for block in blocks:
        block.mlp.act = SigmoidGelu()


def rewrite_for_neural_engine(model, image_module, text_module, size: int, context_length: int) -> None:
    import torch

    torch.manual_seed(0)
    pixels = torch.rand(2, 3, size, size) * 255
    ids = torch.randint(3, 256000, (2, context_length), dtype=torch.int32)
    expected_image, expected_text = image_module(pixels), text_module(ids)
    use_explicit_attention(model)
    use_sigmoid_gelu(model)
    compare("the rewritten image encoder", expected_image, image_module(pixels))
    compare("the rewritten text encoder", expected_text, text_module(ids))


def wrappers(model):
    import torch
    import torch.nn.functional as F

    class Image(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.visual = model.visual

        def forward(self, pixels):
            return F.normalize(self.visual(pixels * (1.0 / 127.5) - 1.0), dim=-1)

    class Text(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.text = model.text

        def forward(self, input_ids):
            return F.normalize(self.text(input_ids.long()), dim=-1)

    return Image().eval(), Text().eval()


def convert(module, example, input_name: str):
    import coremltools as ct
    import numpy as np
    import torch

    traced = torch.jit.trace(module, example, check_trace=False)
    dtype = np.float32 if example.dtype == torch.float32 else np.int32
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name=input_name, shape=tuple(example.shape), dtype=dtype)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
    )
    del traced
    gc.collect()
    return mlmodel


def first_block_weights(mlmodel) -> set[str]:
    """Constants read before the third LayerNorm: the patch embedding and the first vision block."""
    names, layer_norms = set(), 0
    for op in mlmodel._mil_program.functions["main"].operations:
        if op.op_type == "layer_norm":
            layer_norms += 1
        if layer_norms >= 3:
            break
        if op.op_type != "const":
            names.update(v.op.name for v in op.inputs.values() if hasattr(v, "op") and v.op is not None and v.op.op_type == "const")
    return names


def palettize(mlmodel, keep: set[str] = frozenset()):
    """8-bit k-means weights, except the constants in `keep`, which stay float16."""
    import coremltools as ct

    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpPalettizerConfig(mode="kmeans", nbits=8),
        op_name_configs={name: None for name in keep},
    )
    return ct.optimize.coreml.palettize_weights(mlmodel, config)


def encode_ids(tokenizer_json: Path, clean, texts, context_length: int, pad_id: int, eos_id: int):
    from tokenizers import Tokenizer

    tokenizer = Tokenizer.from_file(str(tokenizer_json))
    tokenizer.no_padding()
    tokenizer.no_truncation()
    rows = []
    for text in texts:
        ids = tokenizer.encode(clean(text)).ids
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

    def __init__(self, model, preprocess, open_clip_tokenizer, image_module, text_module, out, samples, size, context_length):
        import numpy as np
        import torch

        self.pad_id, self.eos_id = open_clip_tokenizer.pad_token_id, open_clip_tokenizer.eos_token_id
        ids = encode_ids(out / "tokenizer.json", open_clip_tokenizer.clean_fn, TOKENIZER_CHECK_TEXTS,
                         context_length, self.pad_id, self.eos_id)
        if ids != open_clip_tokenizer(TOKENIZER_CHECK_TEXTS).tolist():
            raise Failure("tokenizer.json ids differ from open_clip's tokenizer")
        if ids != sentencepiece_ids(out / SENTENCEPIECE_FILE, open_clip_tokenizer.clean_fn, TOKENIZER_CHECK_TEXTS,
                                    context_length, self.pad_id, self.eos_id):
            raise Failure(f"{SENTENCEPIECE_FILE} ids differ from open_clip's tokenizer")
        self.ids = ids[: len(PARITY_TEXTS)]
        self.text_torch = [text_module(torch.tensor([row], dtype=torch.int32))[0].numpy() for row in self.ids]

        self.images = sample_images(samples, out, size)
        opened = [open_rgb(path) for _, path in self.images]
        self.pixels = np.stack([contract_pixels(image, size) for image in opened])
        self.image_torch = image_module(torch.from_numpy(self.pixels)).numpy()
        official = torch.stack([preprocess(image) for image in opened])
        official_emb = torch.nn.functional.normalize(model.encode_image(official), dim=-1).numpy()
        self.reference_cos = [cosine(a, b) for a, b in zip(self.image_torch, official_emb)]

    def text(self, path: Path):
        import coremltools as ct
        import numpy as np

        mlmodel = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE)
        core = [mlmodel.predict({"input_ids": np.array([row], dtype=np.int32)})["embedding"][0] for row in self.ids]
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


def save_checked(label: str, fp16, compress: bool, path: Path, measure, keep: set[str] = frozenset()):
    """Saves the palettized model when it keeps parity, else the float16 one; returns the kept cosine and output."""
    if compress:
        palettized = palettize(fp16, keep)
        palettized.save(str(path))
        del palettized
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

    spec = MODELS[args.model]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    compress = args.compression == "palettize"

    step("downloading")
    model, preprocess, open_clip_tokenizer = load_model(spec)
    copy_tokenizer(spec, out)
    size = model.visual.image_size[0] if isinstance(model.visual.image_size, tuple) else model.visual.image_size
    context_length = model.text.context_length
    image_module, text_module = wrappers(model)
    rewrite_for_neural_engine(model, image_module, text_module, size, context_length)
    parity = Parity(model, preprocess, open_clip_tokenizer, image_module, text_module, out,
                    Path(args.samples) if args.samples else None, size, context_length)

    step("converting image")
    image_fp16 = convert(image_module, torch.zeros(BATCH, 3, size, size), "pixels")
    step("checking image")
    # So400m amplifies weight error in its first block about fourfold per block (cosine 0.971 when
    # palettized), and the strided patch conv leaves the Neural Engine when palettized, so both stay float16.
    _, image_core = save_checked("image", image_fp16, compress, out / "image.mlpackage", parity.image,
                                 first_block_weights(image_fp16))
    del image_fp16
    gc.collect()

    step("converting text")
    text_fp16 = convert(text_module, torch.zeros(1, context_length, dtype=torch.int32), "input_ids")
    step("checking text")
    _, text_core = save_checked("text", text_fp16, compress, out / "text.mlpackage", parity.text)
    del text_fp16
    gc.collect()

    step("checking")
    step(f"checking: contract vs official preprocessing cosine min {min(parity.reference_cos):.4f} "
         f"mean {np.mean(parity.reference_cos):.4f}")
    for text, row in zip(PARITY_TEXTS, text_core @ image_core.T):
        step(f"checking: {text!r} -> {parity.images[int(row.argmax())][0]}")
    parity.write(out / "parity.json")

    (out / "pool-model.json").write_text(json.dumps({
        "format": "pool-model/1",
        "id": args.model,
        "name": spec["name"],
        "source": spec["source"],
        "license": LICENSE,
        "licenseURL": spec["licenseURL"],
        "imageSize": size,
        "batchSize": BATCH,
        "dimension": int(parity.text_torch[0].shape[-1]),
        "contextLength": context_length,
        "padTokenID": parity.pad_id,
        "eosTokenID": parity.eos_id,
        "attentionMask": False,
        "textPrefix": "",
        "textCleaning": "canonicalize",
        "crop": "squash",
        "resample": "bicubic",
        "sentencePiece": {"file": SENTENCEPIECE_FILE, "offset": 0, "unknownTokenID": UNKNOWN_ID},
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
