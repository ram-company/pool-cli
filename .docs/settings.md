# Settings

Choices live in one file, `~/.config/pool/config.json`; keys stay in a file of their own. A flag on a command wins over the file.

```bash
pool config show
```

```bash
pool config set search.model metaclip2-b16
```

| Setting | What it picks | Default |
|---|---|---|
| `search.model` | The model search and indexing use | `siglip2` |
| `search.encoders` | How many encoders index at once, 1 to 3 | 3 |
| `describe.describer` | The model that writes descriptions | `apple` |
| `telemetry.enabled` | Whether anonymous [usage counts](telemetry.md) are recorded | `true` |
| `service.power` | When the background service indexes: `pause-on-low-power` (pauses in Low Power Mode and when the Mac is hot), `only-while-charging` or `always`. A `pool index` you run yourself ignores it | `pause-on-low-power` |
| `verify.decider` | The decision model for `--verify` and `pool label` | `clef-local` |
| `providers.<id>.baseURL` | Where a provider is reached | built in |
| `providers.cloudflare.accountID` | The Cloudflare account for Workers AI | none |
| `faceModels` | Face models of your own, programs `pool` runs for `pool index --people` | none |

`POOL_CONFIG` points at another settings file, and `POOL_DATA` moves everything `pool` keeps (index, models, place files) to another folder.

## Providers and keys

`pool providers` lists the services `pool` can call (Gemini, Voyage, Ollama on this Mac, Cloudflare Workers AI, Jev) and whether each has a key. `pool config set providers.<id>.baseURL <url>` points one at a proxy or your own host (https, or http on this Mac), and `pbpaste | pool keys set <id>` stores its key in `keys.json` in pool's data folder, a file only you can read (not the Keychain, so macOS never prompts for it). A key is kept for one address: a provider pointed somewhere else needs its key stored again, so a changed setting cannot send a key to another server.

Keys never go in the settings file, on a command line or in chat. They come from the provider's environment variable or the keys file. A provider you add may name its own variable (`"environment": ["LAB_API_KEY"]`), but not one a built-in provider reads, such as `GEMINI_API_KEY`: the file is refused, so one provider's key cannot be sent to another.

Ids in the file are plain names: lowercase letters, digits, `-` and `_`, up to 64 characters. A describer or decider may also use `.`, to replace a built-in one such as `qwen3.5`.

Agreeing to a remote search model (`pool models install <id> --accept-upload`) is agreeing to the host it uploads to. Point its provider somewhere else afterwards and `pool` stops with `model.upload_not_accepted`, naming the new host, until you install it again.

## A describer of your own

A vision model on any server that speaks the OpenAI chat format becomes a describer with two entries in the file:

```json
{
  "providers": [{ "id": "lab", "kind": "openAICompatible", "baseURL": "http://localhost:1234/v1", "auth": "none" }],
  "describers": [{ "id": "my-vlm", "provider": "lab", "model": "qwen3.5:4b" }]
}
```

```bash
pool index --describe --describer my-vlm --screenshot
```

[Descriptions](descriptions.md) explains what describers are for.

## A face model of your own

A face model `pool` does not ship is a program you name in the file:

```json
{ "faceModels": [{ "id": "desertant", "command": "/usr/local/bin/pool-faces-desertant", "arguments": [] }] }
```

- `id` is a plain name, not one of pool's own face models (`apple`, `apple-faceprint`, `sface`, `auraface`), and used once. It is what `--face-model` and `pool people models` call it, and what its vectors are kept under.
- `command` is an absolute path: it is never looked up on `PATH`, so what runs is the file the settings name. Whether it is there is checked when it is used, so a missing program never stops `pool search`.
- `arguments` is optional, passed as they are.

Any other key in an entry makes the file invalid. The program runs as you and sees every picture the face pass reads: name only one you trust. [People](people.md#a-face-model-of-your-choosing) describes what it gets and the protocol it speaks.
