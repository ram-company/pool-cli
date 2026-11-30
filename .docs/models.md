# Models

`pool` turns photos and search text into vectors with one model at a time. SigLIP 2 B/16, in Pool's Core ML export, is the default and installs itself on the first `pool index` (about 376 MB from Pool's server, each file checked against a checksum pinned in the code, so a file changed on the server is refused), together with Pool's photo category head (a 37 KB file from Hugging Face, pinned by revision and checksum). [Benchmarks](benchmarks.md#which-model) compares it with the others.

```bash
pool models
```

lists every model, which are installed, which is active and how many photos each has indexed.

## Optional models

Three open models convert on your Mac from their authors' weights. Their licences do not let Pool ship them, or they are large. A conversion needs [uv](https://docs.astral.sh/uv/) and takes 2 to 15 minutes:

```bash
pool models install metaclip2-b16 --accept-license
```

```bash
pool models use metaclip2-b16
```

Every model keeps its own vectors in the index, so switching back is instant, and a newly used model indexes the library from scratch. `--model <id>` picks one for a single command.

| Id | Model | Licence |
|---|---|---|
| `metaclip2-b16` | MetaCLIP 2 worldwide B/16 | CC BY-NC 4.0, non-commercial |
| `siglip2-so400m-256` | SigLIP 2 So400m/16 at 256 | Apache 2.0 |
| `mobileclip2-s4` | MobileCLIP2-S4 | Apple research only |

Each install converts the model, checks its vectors against the original, and times it on this Mac's CPU, GPU and Neural Engine to pick the fastest. `pool models check <id>` repeats the check and the timing. The converters pin the exact commit of every repository they download.

Two remote models, `gemini-embedding-2` and `voyage-multimodal-3.5`, run at their provider. They upload every photo they index and every search text, so they install only with `--accept-upload` and a key from [`pool keys`](settings.md#providers-and-keys).

## Bring your own model

Any image-and-text model exported to Core ML can be added from a folder:

```bash
pool models add ~/models/my-clip --id my-clip
```

The folder is what the converters write, so [Sources/pool/Resources/Converters](../Sources/pool/Resources/Converters) are working examples:

| File | What it is |
|---|---|
| `pool-model.json` | The manifest, below |
| `image.mlpackage` or `image.mlmodelc` | Input `pixels`, `[batchSize, 3, imageSize, imageSize]`, RGB 0 to 255 with normalization inside the model; output `embedding`, L2-normalized |
| `text.mlpackage` or `text.mlmodelc` | Input `input_ids` (and `attention_mask` when the manifest says so); output `embedding`, L2-normalized |
| `tokenizer.json` and friends | The model's own Hugging Face tokenizer files, or the SentencePiece file the manifest names |
| `parity.json`, `parity-images/` | Optional: texts, token ids and vectors from the original model. With them `pool` refuses an install whose vectors differ |

```json
{
  "format": "pool-model/1",
  "id": "my-clip",
  "name": "My CLIP B/16",
  "license": "MIT",
  "revision": 1,
  "imageSize": 224,
  "batchSize": 8,
  "dimension": 512,
  "crop": "center",
  "resample": "bicubic",
  "contextLength": 77,
  "padTokenID": 0,
  "eosTokenID": 2,
  "attentionMask": false,
  "textPrefix": ""
}
```

An id that is already installed needs `--replace`. `crop` is `center` or `squash`, `resample` is `bicubic` or `bilinear` (Pillow's filters, which these models are sensitive to), and `revision` goes up when the model's vectors change, so the index re-embeds. The manifest is `pool`'s own because nothing standard describes a Core ML export's inputs and outputs; the tokenizer files are the standard ones. Every file the manifest names sits inside the folder: an absolute path or one with `..` is refused. `pool models add` copies the folder, compiles the packages, runs the check, and times the model on this Mac's engines, as an install does.
