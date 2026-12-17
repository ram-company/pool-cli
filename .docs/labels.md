# Labels

`pool label` asks a decision model which of your labels fits each photo, for building training sets and checking classifiers:

```bash
pool label --labels labels.json --decider clef-local --screenshot --limit 200
```

The labels file maps each label to a sentence saying what belongs under it:

```json
{
  "food": "Food or drink is the main subject",
  "pet": "An animal kept at home"
}
```

Each line of output has the photo's `id`, the chosen `label`, every label's probability and the tokens billed. Nothing is stored in the index, so keep the output if you need it. The photos are chosen with the filters, `--limit` and `--offset`, newest first unless `--sort oldest`; `--distinct` leaves out near-duplicates. When the decider fails every photo of a page it was asked about the same way (it is not running, or its key is refused), `pool label` stops with that error.

## Which decision model

```bash
pool deciders
```

| Id | Runs on | Uploads photos |
|---|---|---|
| `clef-local` (default) | this Mac, through Ollama | no |
| `clef-flash` | Cloudflare Workers AI | yes |
| `clef` | Cloudflare Workers AI | yes |
| `jev` | TypeSafe | yes |

The three remote ones were level on 300 public screenshots, and `clef-flash` is the cheapest at about $0.02 per 1,000 photos. [Benchmarks](benchmarks.md#labellers) has the comparison. A remote decider uploads each photo at 640 px and needs `--accept-upload`. Read the provider's data terms before sending your own photos.

The same decision models check picks in `pool areas --verify`.
