# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#   "torch>=2.7,<2.8",
#   "coremltools>=9.0",
#   "onnx>=1.17",
#   "onnx2torch>=1.5.15",
#   "onnxruntime>=1.22",
#   "opencv-python-headless>=4.12",
#   "huggingface_hub>=0.34",
#   "numpy>=2.0,<2.4",
#   "pillow>=11.0",
#   "scikit-learn>=1.5",
#   "kmeans1d>=0.5",
# ]
#
# [tool.uv]
# exclude-newer = "2026-11-17T00:00:00Z"
# ///
"""Face recognition models (SFace, AuraFace v1) from ONNX to Core ML for `pool`.

Licence: Apache 2.0.
Weights: https://huggingface.co/opencv/face_recognition_sface and https://huggingface.co/fal/AuraFace-v1.
"""

import os

os.environ.setdefault("TQDM_DISABLE", "1")

import argparse
import json
import logging
import shutil
import sys
import warnings
from pathlib import Path

warnings.filterwarnings("ignore")
logging.disable(logging.WARNING)

# mean and std are what the reference runtime applies before the graph: pixels are RGB 0-255 and the
# network sees (pixels - mean) / std. SFace normalises inside its own graph (Sub 127.5, Mul 1/128).
MODELS = {
    "sface": {
        "hub": "opencv/face_recognition_sface",
        "revision": "3d7082438a6e4551e840c9b2bb60b71e8da4b524",
        "file": "face_recognition_sface_2021dec.onnx",
        "name": "SFace",
        "source": "https://huggingface.co/opencv/face_recognition_sface",
        "licenseURL": "https://huggingface.co/opencv/face_recognition_sface/blob/main/LICENSE",
        "mean": 0.0,
        "std": 1.0,
    },
    "auraface": {
        "hub": "fal/AuraFace-v1",
        "revision": "af6d057c9b0ec4071d4c49c80e3539258798b609",
        "file": "glintr100.onnx",
        "name": "AuraFace v1",
        "source": "https://huggingface.co/fal/AuraFace-v1",
        "licenseURL": "https://huggingface.co/fal/AuraFace-v1/blob/main/LICENSE.md",
        "mean": 127.5,
        "std": 127.5,
    },
}

LICENSE = "Apache License 2.0"
SIZE = 112
SAMPLES = 8
TORCH_MIN_COSINE = 0.9999
MIN_COSINE = {16: 0.99, 8: 0.98}
IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png", ".heic", ".tif", ".tiff", ".bmp", ".webp"}


def step(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


class Failure(Exception):
    pass


def load_onnx(spec):
    import onnx
    from huggingface_hub import hf_hub_download

    path = hf_hub_download(spec["hub"], spec["file"], revision=spec["revision"])
    model = onnx.load(path)
    graph = model.graph
    # The rule the model family's own runtime uses to decide whether the graph already normalises its input.
    heads = [node.name for node in graph.node[:8]]
    normalises = any(n.startswith(("Sub", "_minus")) for n in heads) and any(n.startswith(("Mul", "_mul")) for n in heads)
    if normalises != (spec["mean"] == 0.0 and spec["std"] == 1.0):
        raise Failure(f"{spec['file']} input normalisation differs from what this converter expects")
    # Older exporters list weights as graph inputs too; onnx2torch would turn them into model arguments.
    weights = {init.name for init in graph.initializer}
    data = [i for i in graph.input if i.name not in weights]
    del graph.input[:]
    graph.input.extend(data)
    if len(data) != 1 or [d.dim_value for d in data[0].type.tensor_type.shape.dim][1:] != [3, SIZE, SIZE]:
        raise Failure(f"{spec['file']} does not take one [N, 3, {SIZE}, {SIZE}] input")
    return model


def wrapper(spec, onnx_model):
    import torch
    import torch.nn.functional as F
    from onnx2torch import convert

    torch.set_grad_enabled(False)
    network = convert(onnx_model).eval()

    class Face(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.network = network
            self.register_buffer("scale", torch.tensor(1.0 / spec["std"]))
            self.register_buffer("shift", torch.tensor(-spec["mean"] / spec["std"]))

        def forward(self, pixels):
            return F.normalize(self.network(pixels * self.scale + self.shift), dim=-1)

    return Face().eval()


def square(image):
    from PIL import Image

    w, h = image.size
    side = min(w, h)
    left, top = (w - side) // 2, (h - side) // 2
    return image.crop((left, top, left + side, top + side)).resize((SIZE, SIZE), Image.Resampling.BILINEAR)


def sample_images(samples: Path | None, out: Path):
    import numpy as np
    from PIL import Image, ImageOps

    folder = out / "parity"
    folder.mkdir(exist_ok=True)
    if samples is not None:
        files = sorted(p for p in samples.iterdir() if p.suffix.lower() in IMAGE_SUFFIXES)[:SAMPLES]
        if len(files) < SAMPLES:
            raise Failure(f"--samples needs at least {SAMPLES} images, found {len(files)}")
        sources = [ImageOps.exif_transpose(Image.open(p)).convert("RGB") for p in files]
    else:
        rng = np.random.default_rng(7)
        sources = []
        for _ in range(SAMPLES):
            h, w = int(rng.integers(SIZE, SIZE * 3)), int(rng.integers(SIZE, SIZE * 3))
            y, x = np.mgrid[0:h, 0:w]
            base = rng.uniform(0, 255, 3)
            pixels = np.stack([(base[c] + x * rng.uniform(-1, 1) + y * rng.uniform(-1, 1)) % 256 for c in range(3)], -1)
            pixels += rng.normal(0, 12, pixels.shape)
            sources.append(Image.fromarray(pixels.clip(0, 255).astype(np.uint8)))
    names = []
    for index, image in enumerate(sources):
        name = f"parity/{index}.png"
        square(image).save(out / name)
        names.append(name)
    return names


def cosine(a, b) -> float:
    import numpy as np

    a, b = np.asarray(a, dtype=np.float64).ravel(), np.asarray(b, dtype=np.float64).ravel()
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)))


def onnx_reference(spec, onnx_model, rgb):
    """The model's documented runtime path: OpenCV BGR image, blobFromImage with swapRB, onnxruntime on CPU."""
    import cv2
    import numpy as np
    import onnxruntime

    options = onnxruntime.SessionOptions()
    options.log_severity_level = 3
    session = onnxruntime.InferenceSession(onnx_model.SerializeToString(), options, providers=["CPUExecutionProvider"])
    name = session.get_inputs()[0].name
    rows = []
    for pixels in rgb:
        bgr = np.ascontiguousarray(pixels[:, :, ::-1])
        blob = cv2.dnn.blobFromImage(bgr, 1.0 / spec["std"], (SIZE, SIZE), (spec["mean"],) * 3, swapRB=True)
        rows.append(session.run(None, {name: blob.astype(np.float32)})[0][0])
    rows = np.stack(rows).astype(np.float64)
    return rows / np.linalg.norm(rows, axis=1, keepdims=True)


def convert(module):
    import coremltools as ct
    import numpy as np
    import torch

    example = torch.randint(0, 256, (1, 3, SIZE, SIZE)).float()
    traced = torch.jit.trace(module, example, check_trace=False)
    return ct.convert(
        traced,
        inputs=[ct.TensorType(name="pixels", shape=tuple(example.shape), dtype=np.float32)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
    )


def palettize(mlmodel):
    import coremltools as ct

    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpPalettizerConfig(mode="kmeans", nbits=8)
    )
    return ct.optimize.coreml.palettize_weights(mlmodel, config)


def core_ml_cosines(path: Path, pixels, reference):
    import coremltools as ct

    mlmodel = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE)
    return [cosine(mlmodel.predict({"pixels": pixels[i : i + 1]})["embedding"], reference[i]) for i in range(len(pixels))]


def run(args) -> None:
    import numpy as np
    import torch
    from PIL import Image

    spec = MODELS[args.model]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    step("downloading")
    onnx_model = load_onnx(spec)
    names = sample_images(Path(args.samples) if args.samples else None, out)
    rgb = [np.asarray(Image.open(out / name).convert("RGB")) for name in names]
    pixels = np.stack([image.transpose(2, 0, 1) for image in rgb]).astype(np.float32)
    reference = onnx_reference(spec, onnx_model, rgb)

    step("checking: PyTorch wrapper")
    module = wrapper(spec, onnx_model)
    torch_cos = [cosine(module(torch.from_numpy(pixels[i : i + 1]))[0].numpy(), reference[i]) for i in range(SAMPLES)]
    step(f"checking: PyTorch wrapper vs ONNX cosine min {min(torch_cos):.6f}")
    if min(torch_cos) < TORCH_MIN_COSINE:
        raise Failure(f"PyTorch wrapper parity {min(torch_cos):.6f} is below {TORCH_MIN_COSINE}")

    step("converting")
    mlmodel = convert(module)
    if args.weights == 8:
        step("palettizing")
        mlmodel = palettize(mlmodel)
    package = out / "face.mlpackage"
    if package.exists():
        shutil.rmtree(package)
    mlmodel.save(str(package))

    step("checking: Core ML")
    core_cos = core_ml_cosines(package, pixels, reference)
    floor = MIN_COSINE[args.weights]
    step(f"checking: {args.weights}-bit Core ML vs ONNX cosine min {min(core_cos):.5f} mean {np.mean(core_cos):.5f}")
    if min(core_cos) < floor:
        raise Failure(f"Core ML {args.weights}-bit parity {min(core_cos):.5f} is below {floor}")

    (out / "parity.json").write_text(json.dumps({
        "inputs": names,
        "embeddings": [row.tolist() for row in reference],
    }))
    (out / "pool-face-model.json").write_text(json.dumps({
        "format": "pool-face-model/1",
        "id": args.model,
        "name": spec["name"],
        "source": spec["source"],
        "license": LICENSE,
        "licenseURL": spec["licenseURL"],
        "revision": 1,
        "hubRevision": spec["revision"],
        "inputSize": SIZE,
        "dimension": int(reference.shape[1]),
        "weights": "float16" if args.weights == 16 else "palette8",
    }, indent=2) + "\n")
    step("done")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True, choices=sorted(MODELS))
    parser.add_argument("--out", required=True)
    parser.add_argument("--samples", help=f"folder whose first {SAMPLES} images become the parity inputs")
    parser.add_argument("--weights", type=int, choices=[16, 8], default=16,
                        help="float16 weights, or 8-bit k-means palettized weights")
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
