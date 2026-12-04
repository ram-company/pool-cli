# Hybrid search and descriptions

An image model is good at what a photo looks like. It is weaker at specifics: a brand, a product, the title of an article. Those are usually written in the photo, so hybrid search ranks by the text read from each photo and the image together.

```bash
pool index --read-text --screenshot
```

```bash
pool search "adidas adizero evo sl trainers"
```

Once text was read in any photo, a search with text ranks this way by itself. `--hybrid` asks for it before that too, which only matters with descriptions and no read text, and `--no-hybrid` ranks by the image alone, with scores in order.

Reading text is opt-in and stored, so it runs once: about 20 ms a photo on the Mac, and 4 to 8 photos a second at best for those only in iCloud, which Photos then keeps on the Mac (about 0.7 MB each). `--words` filters by the same text literally; ranking by words only changes the order.

## How hybrid search ranks

Hybrid search takes the top 1,000 photos by image similarity and the top 1,000 by full-text match on the photos' words, and merges the two rankings by reciprocal rank. Scores in the output stay image similarities.

- A search's telling words are those that at least one photo's text holds and at most half of them do, so "a", "of" and a word no photo shows decide nothing. A photo matches when its words hold two thirds of them, counted by rarity: missing a common word is forgiven, missing the rare one is not.
- Only photos with words are re-ordered, among themselves. Among the top 1,000 by image a photo without text keeps its place, so camera photos rank there as they do with `--no-hybrid`. A photo that only its words find from beyond the 1,000 joins them, so the photos after the 1,000 follow that many places later, in the same order.
- A result says in `filterCoverage` how many photos have been read, so a partly read library is not mistaken for a complete answer.

## What it gains

On 454 public screenshots, searching for one product or article by name put the right screenshot first 78.9% of the time with images alone and 83.5% with `--hybrid`, and in the top five 89.9% against 93.6%. Searches for a kind of screen (a checkout page, an iOS app) did not change. On 30 everyday searches of a real screenshot library, judged blind, it was better in 14, worse in 10 and level in 6: better when the search names something written on the screen ("stripe payment", "order receipt"), worse when it names a kind of screen ("boarding pass", "telegram chat"), where a screenshot that only mentions the word can outrank one that is the thing. From 0.2.0 it is what a search with text does once text was read; for a kind of screen, `--no-hybrid` ranks by the image alone. [Benchmarks](benchmarks.md#hybrid-search) has the tables.

## Descriptions

A describer is a vision model that writes a few sentences per photo. Hybrid search uses them beside the read text when they exist.

```bash
pool index --describe --screenshot
```

```bash
pool describers
```

| Id | Runs on | A screenshot takes | Uploads photos |
|---|---|---|---|
| `apple` (default) | this Mac, Apple's on-device model (macOS 27) | about 22 s | no |
| `qwen3.5` | this Mac, Qwen 3.5 4B through Ollama | about 6 s | no |
| `gemini-3.1-flash-lite` | Google | not measured; about $0.0003 at list price | yes |

On screenshots no describer improved on the read text, and 9,000 screenshots take about 15 hours with `qwen3.5` and about 55 with `apple`. Photos without text are where descriptions could still help; that has not been measured. Describing is opt-in, never runs in the background service, and is stored so it runs once. A remote describer needs `--accept-upload`. [Settings](settings.md#a-describer-of-your-own) shows how to add a vision model on your own server. Text read from the photo goes to the describer as a hint.
