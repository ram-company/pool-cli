# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#   "torch>=2.7,<2.8",
#   "coremltools>=9.0",
#   "open_clip_torch>=4.2.1",
#   "timm>=1.0.31",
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
"""Apple MobileCLIP2 to Core ML for `pool`.

Licence: Apple Machine Learning Research Model License (research use only).
Weights: https://huggingface.co/timm/MobileCLIP2-S4-OpenCLIP (open_clip copy of apple/MobileCLIP2-S4).
"""

import os

os.environ.setdefault("TQDM_DISABLE", "1")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")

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
    "mobileclip2-s4": {
        "arch": "MobileCLIP2-S4",
        "pretrained": "dfndr2b",
        "hub": "timm/MobileCLIP2-S4-OpenCLIP",
        "revision": "07c7be98ae338bbfe285eb669662d739432e6f14",
        "name": "MobileCLIP2-S4",
        "source": "https://huggingface.co/apple/MobileCLIP2-S4",
        "licenseURL": "https://huggingface.co/apple/MobileCLIP2-S4/blob/main/LICENSE",
        "imagePaletteGroup": 32,
    },
}

LICENSE = "Apple Machine Learning Research Model License: research use only"
TOKENIZER_FILES = ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json")
PARITY_TEXTS = ["a dog on a beach", "собака на пляже", "two people at a table with food", "a screenshot of a chat"]
BATCH = 8
PAD_ID = 0
EOS_ID = 49407
MIN_COSINE = 0.99
PATCH_MAX_ABS = 1e-5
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
    from timm.utils.model import reparameterize_model

    torch.set_grad_enabled(False)
    model, _, preprocess = open_clip.create_model_and_transforms(spec["arch"], pretrained=spec["pretrained"])
    require_pinned(spec["hub"], spec["revision"])
    model = reparameterize_model(model.eval()).eval()
    return model, preprocess, open_clip.get_tokenizer(spec["arch"])


def wrappers(model, preprocess):
    import torch
    import torch.nn.functional as F

    normalize = next(t for t in preprocess.transforms if type(t).__name__ == "Normalize")
    mean = torch.tensor(normalize.mean, dtype=torch.float32).view(1, 3, 1, 1)
    std = torch.tensor(normalize.std, dtype=torch.float32).view(1, 3, 1, 1)

    class Image(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.model = model
            self.register_buffer("scale", 1.0 / (255.0 * std))
            self.register_buffer("shift", -mean / std)

        def forward(self, pixels):
            return F.normalize(self.model.encode_image(pixels * self.scale + self.shift), dim=-1)

    class Text(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.model = model

        def forward(self, input_ids):
            return F.normalize(self.model.encode_text(input_ids.long()), dim=-1)

    return Image().eval(), Text().eval()


def fastvit_attention_forward(self, x):
    import torch

    B, C, H, W = x.shape
    x = x.flatten(2).transpose(-2, -1)
    q, k, v = self.qkv(x).reshape(B, -1, 3, self.num_heads, self.head_dim).permute(2, 0, 3, 1, 4).unbind(0)
    x = torch.nn.functional.scaled_dot_product_attention(q, k, v)
    x = self.proj(x.transpose(1, 2).flatten(2))
    return x.transpose(-2, -1).reshape(B, C, H, W)


def assert_close(label: str, expected, actual) -> None:

    expected = expected.double().reshape(-1)
    actual = actual.double().reshape(-1)
    max_abs = float((expected - actual).abs().max())
    cos = float(expected @ actual / (expected.norm() * actual.norm() + 1e-12))
    if max_abs > PATCH_MAX_ABS or cos < PATCH_MIN_COSINE:
        raise Failure(f"{label} changed after the export patch: max_abs {max_abs:.2e}, cosine {cos:.9f}")


def patch_fastvit_attention(image_module, example) -> None:
    """timm's FastViT attention reshapes with N = H * W, which traces to aten::Int that coremltools cannot fold."""
    import torch
    from timm.models import fastvit

    torch.manual_seed(101)
    probe = fastvit.Attention(dim=64, head_dim=16, qkv_bias=True).eval()
    x = torch.randn(2, 64, 8, 8)
    assert_close("FastViT attention", fastvit.Attention.forward(probe, x), fastvit_attention_forward(probe, x))
    expected = image_module(example)
    fastvit.Attention.forward = fastvit_attention_forward
    assert_close("image encoder", expected, image_module(example))


def convert(module, example, input_name: str):
    import coremltools as ct
    import numpy as np
    import torch

    traced = torch.jit.trace(module, example, check_trace=False)
    dtype = np.float32 if example.dtype == torch.float32 else np.int32
    return ct.convert(
        traced,
        inputs=[ct.TensorType(name=input_name, shape=tuple(example.shape), dtype=dtype)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
    )


def palettize(mlmodel, group_size: int | None = None):
    """One 8-bit palette per tensor, or per group of output channels where one palette loses parity."""
    import coremltools as ct

    grouping = {"granularity": "per_grouped_channel", "group_size": group_size, "num_kmeans_workers": 4} if group_size else {}
    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpPalettizerConfig(mode="kmeans", nbits=8, **grouping)
    )
    return ct.optimize.coreml.palettize_weights(mlmodel, config)


def encode_ids(tokenizer_json: Path, texts, context_length: int):
    from tokenizers import Tokenizer

    tokenizer = Tokenizer.from_file(str(tokenizer_json))
    tokenizer.no_padding()
    tokenizer.no_truncation()
    rows = []
    for text in texts:
        ids = tokenizer.encode(text).ids
        if len(ids) > context_length:
            ids = ids[: context_length - 1] + [EOS_ID]
        rows.append(ids + [PAD_ID] * (context_length - len(ids)))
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

    w, h = image.size
    side = min(w, h)
    left, top = (w - side) // 2, (h - side) // 2
    square = image.crop((left, top, left + side, top + side)).resize((size, size), Image.Resampling.BILINEAR)
    return np.asarray(square, dtype=np.float32).transpose(2, 0, 1)


def cosine(a, b) -> float:
    import numpy as np

    a, b = np.asarray(a, dtype=np.float64), np.asarray(b, dtype=np.float64)
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)))


class Parity:
    """PyTorch references for the parity texts and images, and Core ML comparisons against them."""

    def __init__(self, model, preprocess, open_clip_tokenizer, image_module, text_module, out, samples, size, context_length):
        import numpy as np
        import torch

        self.ids = encode_ids(out / "tokenizer.json", PARITY_TEXTS, context_length)
        if self.ids != open_clip_tokenizer(PARITY_TEXTS).tolist():
            raise Failure("tokenizer.json ids differ from open_clip's tokenizer for the parity texts")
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


def save_checked(label: str, fp16, compress: bool, path: Path, measure, group_size: int | None = None):
    """Saves the palettized model when it keeps parity, else the float16 one; returns the kept cosine and output."""
    if compress:
        palettized = palettize(fp16, group_size)
        palettized.save(str(path))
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
    model, preprocess, open_clip_tokenizer = load_model(spec)
    for name in TOKENIZER_FILES:
        shutil.copyfile(hf_hub_download(spec["hub"], name, revision=spec["revision"]), out / name)
    size = model.visual.image_size[0] if isinstance(model.visual.image_size, tuple) else model.visual.image_size
    context_length = model.text.context_length
    image_module, text_module = wrappers(model, preprocess)
    image_example = torch.randint(0, 256, (BATCH, 3, size, size)).float()
    patch_fastvit_attention(image_module, image_example)
    parity = Parity(model, preprocess, open_clip_tokenizer, image_module, text_module, out,
                    Path(args.samples) if args.samples else None, size, context_length)

    step("converting image")
    image_fp16 = convert(image_module, image_example, "pixels")

    step("converting text")
    text_fp16 = convert(text_module, torch.zeros(1, context_length, dtype=torch.int32), "input_ids")

    step("checking")
    _, text_core = save_checked("text", text_fp16, compress, out / "text.mlpackage", parity.text)
    _, image_core = save_checked("image", image_fp16, compress, out / "image.mlpackage", parity.image,
                                 spec.get("imagePaletteGroup"))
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
        "padTokenID": PAD_ID,
        "eosTokenID": EOS_ID,
        "attentionMask": False,
        "textPrefix": "",
        "textCleaning": "none",
        "crop": "center",
        "resample": "bilinear",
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
