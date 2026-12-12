# Benchmarks

Every number `pool`'s documentation quotes, with how it was measured. All of it was measured on one Mac: a MacBook Pro (Mac16,8), Apple M4 Pro, 24 GB, macOS 27.2.1, on 17 November 2026, except [A first index on a phone](#a-first-index-on-a-phone), which was measured on an iPhone. The baseline is Pool's SigLIP 2 B/16 export through Core ML, which is `pool`'s default.

## Which model

| Model | Screenshots: surface / app | Library photos | Photos/s, steady | Photos/s, short run | Search | Licence |
|---|---|---|---|---|---|---|
| **SigLIP 2 B/16, Pool's export (`siglip2`), the default** | 54.9% / 73.2% | 35.6% | 361 | 170 | 0.13 s | Apache 2.0 |
| MetaCLIP 2 worldwide B/16 (`metaclip2-b16`) | 60.4% / 83.6% | 32.2% | 429 | 256 | 0.06 s | CC BY-NC 4.0 |
| SigLIP 2 So400m/16 at 256 (`siglip2-so400m-256`) | 71.5% / 86.8% | 30.3% | 59 | 56 | 0.12 s | Apache 2.0 |
| MobileCLIP2-S4 (`mobileclip2-s4`) | 38.9% / 56.0% | not judged | 215 | not re-measured | 0.24 s | Apple research only |

What to take from it:

- **Stay on the default for camera photos.** No model beat it there.
- **MetaCLIP 2 is better on screenshots at the same speed.** Its licence is non-commercial, so it is opt-in.
- **SigLIP 2 So400m is the most accurate on screenshots** and six times slower to index.
- **MobileCLIP2-S4 is not recommended:** less accurate, and English only.

Two more were tried and dropped without a full measurement. SigLIP 2 So400m/16 at 384 ran at about 12 photos/s on the Neural Engine, which is too slow. Jina CLIP v2 (0.9B parameters at 512 px) never produced a conversion that passed the check against its original.

How each column was measured:

- **Screenshots** is zero-shot accuracy on a private set of 1,265 labelled screenshots: one text prompt per class, the best-scoring class per screenshot. Surface has 9 classes (reel, pin, post, product page, article…), app has 7 (Instagram, Pinterest, X, Spotify…). Its labels are provisional, not human-verified.
- **Library photos** is the share of each model's top 8 that a judge accepted, over 26 queries (20 English, 6 Russian) on the same 2,999 recent photos of one library. The judge saw unlabelled rows in shuffled order. The three models differ by 7 to 11 photos out of 208, from one judge: read it as "no model beats the baseline on camera photos", not as a ranking.
- **Steady** is `pool bench`: 768 library thumbnails through three encoders at once (Neural Engine, GPU and CPU), preprocessing included, after loading. **Short run** is indexing the 1,265 full-size screenshots from disk in a new process, which includes decoding and the first seconds on a stand-in engine.
- **Search** is one text search returning 10 results in a new process, on the 1,265-screenshot index (median of five).

## Which engine

The same baseline model, 768 library thumbnails, batches handed to whichever encoder is free:

| Engine | Photos/s |
|---|---|
| Core ML, CPU only | 142 |
| Core ML, CPU+GPU | 141 |
| Core ML, all units, Core ML's own split | 152 to 201 between runs |
| Core ML, CPU+Neural Engine | 207 |
| Core ML, Neural Engine and CPU encoders together | 329 |
| Core ML, Neural Engine and GPU encoders together | 340 |
| **Core ML, Neural Engine, GPU and CPU encoders together** | **361** (429 for MetaCLIP 2) |
| Core AI (`.aimodel`), plain export | 159 |
| Core AI, model re-authored to its Neural Engine layout rules | 184 |

`pool index` therefore runs three Core ML encoders, one per compute unit (`--encoders 3`, the default; the background service uses one so the GPU stays free). Core AI was measured the same day in a separate probe at batch 48, not through `pool bench`; it does not beat Core ML, which already keeps 283 of the baseline's 284 operations on the Neural Engine. The one operation left out, the patch-embedding convolution, cannot run there with 8-bit palettized weights. `pool`'s own converters keep that layer in float16 so every operation lands on the Neural Engine (MetaCLIP 2: 210 to 218 photos/s); doing the same in Pool's export measured 3 to 5% faster in the probe. That export also takes 25 s to load on the Neural Engine in every new process and runs on a GPU stand-in meanwhile, which is why its short-run number trails its steady one by more than the others.

The best engine also differs by model and by task, so nothing is hard-coded for converted models: `pool models install` times CPU, GPU and Neural Engine on the Mac it runs on and records the fastest for text queries and the order of the indexing encoders. One query in a new process, load plus answer:

| Text model | CPU only | CPU+GPU | CPU+Neural Engine |
|---|---|---|---|
| SigLIP 2 B/16, Pool's export | 0.019 s | 0.125 s | 0.021 s |
| MetaCLIP 2 B/16 | 0.013 s | 0.103 s | 0.026 s |

## What made it fast

| Change | Before | After |
|---|---|---|
| Text search over 49,000 photos (query encoder on CPU, scoring reads only id, location and vector, Accelerate dot product) | 0.34 s | 0.14 s |
| Similar photos over 49,000 photos (the scoring change, then an index for the per-model vector count) | 0.17 s | 0.04 s |
| MetaCLIP 2 search (memory-mapped piece table instead of loading a 900,000-piece vocabulary; token table outside the text model) | 1.4 s | 0.06 s |
| MetaCLIP 2 indexing end to end (resize packs a batch on every core) | 77 photos/s | 170 with one encoder, 256 with three |
| Baseline with a third, CPU encoder | 340 photos/s | 361 |
| Each `pool index` pass on a 49,000-photo library, before embedding starts (captions and keywords are read only for photos that changed) | about 28 s | about 3 s |
| A pass with nothing new, which the background service runs on every library change (it no longer loads the model first) | about 45 s | 2 s |
| Loading thumbnails for indexing, 16 at once (with Full Disk Access; PhotoKit alone without it) | 879 photos/s | 2,219 |

## The first search

A search embeds its text first, and the first search in a new process loads the text model to do it. Measured on 30 November 2026 with the default model's text side on the CPU, as search runs it, six queries one after another in a new test process, three processes each way:

| First query in a new process | Loading and the first query | Each later query |
|---|---|---|
| Core ML has the model ready from an earlier process | 0.10, 0.18, 0.11 s | 6 to 19 ms |
| Core ML prepares it again (the model's folder copied to a path never loaded from, as after an update or once macOS has dropped its cache) | 0.51, 0.48, 0.48 s | 6 ms |

That is the model alone, with its files in memory. A Mac that has sat idle also reads the model and the index from disk: an agent using pool 0.1.2 on a 50,000-photo library measured 0.7 to 2.1 s for the first search after idle and 0.12 to 0.26 s for later ones, which is where the README's numbers come from.

What a match carries to be checked (`category`, `traits`, `keywords`, `hasText`, `textMatch`) is read for the page alone, one indexed read per result and no model. Measured on 30 November 2026 on a generated index of 50,000 photos (3-number vectors, a third with read text, 20,000 in an auto album), 30 results, release build, median of 15:

| Search | Without them | With them |
|---|---|---|
| Text | 26.7 ms | 27.2 ms |
| Text and `--words` (a piece of read text for each result) | 21.8 ms | 22.6 ms |

## Languages

A Russian search ("dog in snow" in Russian) ranked photos far worse than its English translation with the default model, so the text path was checked for a fault on 30 November 2026:

- **Tokens**: the engine's tokenizer gives the same ids as the reference SentencePiece library on the bundled `siglip2_tokenizer.model` for English, Russian, German, Spanish and Turkish text once both take the same canonical form (lower case, ASCII punctuation such as an apostrophe left out), with the end-of-text token added; nothing is cut at 64 tokens for a short search.
- **Text vectors**: 20 short English captions and their Russian, German and Spanish translations, each embedded by the engine's text encoder. Cosine between a caption and its translation, against the same caption and the 19 other translations:

| Language | Caption and its translation | Lowest pair | Unrelated captions, mean | Unrelated, highest | Translation is the closest English caption |
|---|---|---|---|---|---|
| Russian | 0.893 | 0.859 | 0.686 | 0.836 | 20 of 20 |
| German | 0.921 | 0.842 | 0.691 | 0.829 | 20 of 20 |
| Spanish | 0.931 | 0.874 | 0.710 | 0.869 | 20 of 20 |

Each translation lands closest to its own English caption, so the text reaches the model whole. What is left is the model: a photo's similarity to text sits around 0.1 to 0.2, where the 0.07 to 0.11 a translation lies from its English caption reorders the results. It is a limit of the model, not a fault to fix: write searches in English, or give the English wording beside the other one.

## Understanding a search

PoolKit can read dates, places, people, kinds and other filters out of a typed search (`PoolSearchGrammar`) and offer them as candidates. The question that decides whether a candidate may ever be applied is whether it hides a photo the person meant. Measured on 30 November 2026 on this Mac with the rules frozen first, then run once on sets nobody tuned them against:

- **The sets**: 300 English, 120 German and 120 Russian searches, written and labelled blind from a written specification (what counts as certain, the date conventions, the names the index knows, a fixed clock and time zone per language). Two labellers labelled each search, and their 13 disagreements were settled by the specification. The labellers were instances of one language model, not people, so agreement (299 of 300, 119 of 120, 116 of 120 on certain filters) overstates what people would reach.
- **Harmful**: a search with at least one applied filter that hides a photo the labels say was meant, or that takes a describing word out of the text the model ranks by. A filter the rules leave out is not harm: its words stay in the text.
- **Passthrough**: a search with nothing to read must come back as typed, byte for byte, with no filter.
- With every certain candidate accepted:

| Set | Searches | Every slot exact | Harmful (95% interval) | One-sided 95% upper bound | Passthrough intact | Suggestions that were meant | Meant filters applied or suggested | Reading time, median / 95th percentile |
|---|---|---|---|---|---|---|---|---|
| English | 300 | 94.0% | 0 (0.0 to 1.3%) | 0.89% | 166 of 166 | 57.8% | 96.2% | 0.60 / 0.99 ms |
| German | 120 | 96.7% | 0 (0.0 to 3.1%) | 2.20% | 63 of 63 | 61.5% | 93.5% | 0.61 / 1.06 ms |
| Russian | 120 | 94.2% | 0 (0.0 to 3.1%) | 2.20% | 59 of 59 | 59.6% | 94.3% | 0.61 / 0.99 ms |

The regression set (135 searches: dates across New Year and daylight saving, Sunday and Monday weeks, southern seasons, names that are also words or places, negation, quoted text, numbers that are not years, emoji) has 0 harmful, 41 of 41 passthrough intact and 6 of 6 labelled spans exact. `swift test` in PoolKit's package runs the regression set and the three sets as the gate: zero harmful, passthrough intact, labelled spans exact. The intervals are Wilson intervals.

What this does not show: whether applying the filters ranks the meant photos higher. That needs a labelled photo set with known dates and places, and it has not been measured, so nothing is applied without the person or agent asking. No single kind of filter has the roughly 300 applications a bound below 1% needs on its own (dates come closest, with 147 across all sets).

## Hybrid search

Does `pool search --hybrid` beat the image model alone? Measured on 18 November 2026 on 454 public screenshots sampled from the intent benchmark, indexed with `siglip2`; Vision found text in 405 of them. Two checks:

- **Find one item**: 109 searches for a product or an article by the words in the screenshot's source address, so no model wrote its own questions. One search is 0.9 points.
- **A kind of screen**: the surface and platform searches of the screenshot check, scored by rank (mean average precision).

| Ranked by | Seconds a screenshot | Top result right | In the top 5 | Kind of screen, mAP: surface / platform |
|---|---|---|---|---|
| Images alone | | 78.9% | 89.9% | 0.525 / 0.573 |
| **`--hybrid`: images and the text read from the photo** | 0.02 | 83.5% | 93.6% | 0.525 / 0.568 |
| The same, plus `qwen3.5` descriptions | 5.9 | 80.7% | 91.7% | 0.529 / 0.585 |
| The same, plus `apple` descriptions, 203 of 454 described | 22 | 82.6% | 92.7% | 0.518 / 0.568 |
| The same, plus FastVLM 1.5B descriptions | 2.0 | 78.0% | 89.9% | 0.520 / 0.575 |

Read text gains 5 searches out of 109 and costs nothing on kinds of screen. No describer adds to it on finding one item; `qwen3.5` descriptions help kinds of screen a little. `qwen3.5` and `apple` ran two at a time; `apple` was stopped after 193 screenshots in 72 minutes. FastVLM's weights are under Apple's research licence, and it ran through an OpenAI-compatible server (MLX), one request at a time. Photos without text were not measured.

How many of a search's telling words a photo's text must hold, measured with read text alone. A telling word is one that at least one photo's text holds and at most half of them do:

| A photo matches when its text holds | Top result right | In the top 5 | mAP: surface / platform |
|---|---|---|---|
| Any telling word | 81.7% | 92.7% | 0.372 / 0.458 |
| Half of them, by count | 81.7% | 92.7% | 0.464 / 0.437 |
| Two thirds of them, by count | 81.7% | 93.6% | 0.526 / 0.502 |
| **Two thirds of them, by rarity, as shipped** | 83.5% | 93.6% | 0.525 / 0.568 |
| Every one | 82.6% | 91.7% | 0.525 / 0.573 |

Every word is as good on this benchmark, whose searches are the page's own title, but finds nothing for everyday wording: on a library of 9,000 screenshots it changed the results of 4 searches out of 10, two thirds by rarity of 8.

A second check on a real library, because the benchmark's searches are page titles: 30 everyday searches over one person's 9,000 screenshots, the top 5 with and without `--hybrid` rendered as two contact sheets and judged blind by a vision-language model, which counted the relevant results on each.

| 30 searches | |
|---|---|
| Same top 5 either way | 4 |
| `--hybrid` better | 14 |
| Images alone better | 10 |
| Tie | 2 |
| Relevant results in the 26 that differ | 57 of 130 with `--hybrid`, 53 with images alone |

`--hybrid` won where the search names something written on the screen ("stripe payment" 3 relevant against 0, "linear issue" 3 against 0, "order receipt" 5 against 3). Images alone won where it names a kind of screen ("boarding pass" 4 against 1, "telegram chat" 3 against 0, "youtube video" 4 against 2): a screenshot that only mentions the word outranks one that is the thing. One judge, one run.

Which photos are re-ordered, measured with `qwen3.5` descriptions alone under the every-word rule:

| Rule | Top result right | In the top 5 | mAP: surface / platform |
|---|---|---|---|
| 96 of 454 described, a photo without words counts its image rank twice | 72.5% | 83.5% | 0.485 / 0.519 |
| 96 of 454 described, photos without words keep their place, as shipped | 78.0% | 90.8% | 0.520 / 0.574 |

## What the first run downloads

The first `pool index` fetches these once, before it reads a photo. Sizes are the bytes `pool` checks each file against, pinned in its code.

| What | Size |
|---|---|
| SigLIP 2 image encoder | 92.7 MB |
| SigLIP 2 text encoder and its token table | 283.1 MB |
| Screenshot classifier | 0.4 MB |
| **The search model, in all** | **376.2 MB** |
| Photo category head, from Hugging Face | 37 KB |

`pool places install`, which only runs when asked, adds about 47 MB. An optional model converts on the Mac and fetches its authors' weights, a few GB.

## Photos that are only in iCloud

A job that needs more than a thumbnail (`--read-text`, `--describe`) has to fetch each photo that is not on the Mac. Measured on 18 November 2026 with `pool bench --icloud`, on battery, on a link that measured 220 to 280 Mbit/s throughout. Every row got the same mix of photos, 20 to 36 of them, 12 at once, at 1024 px on the short side.

| Way of fetching | Photos it got | Photos a second | File per photo |
|---|---|---|---|
| The image manager, downloading as needed (what jobs did before) | 18 of 30; 5 of 24 where the photos are small or cropped | 0.4 to 5.7 | not exposed |
| The photo's encoded file from the image manager | 19 of 30 | 1.4 to 4.6 | 1.2 to 1.6 MB |
| The photo's own resource | 29 of 30 | 0.3 to 7.0 | 1.5 to 1.7 MB |
| **What jobs use, as shipped** | 30 of 30, and 20 of 20 three more times | 0.5 to 4.1 | 0.5 to 0.7 MB |

The image manager's misses are answers smaller than asked: for small and cropped photos it returns a stand-in, and its resize of a long page capture is too narrow to read. On a 49,661-photo library that left about 3,200 photos unread on every pass.

The ranges are wide because the same fetch varied tenfold between runs minutes apart: the time goes into the download operation inside Photos, whose median went from 1.4 s to 5.8 s within twenty minutes. That is why rows are compared on the same photos, back to back.

How many at once, through the image manager, 150 seconds each: 2 gave 65 photos a minute, 6 gave 221, 12 gave 262, 32 gave 275.

`pool index --read-text` on that library, four minutes, as shipped: 1,915 photos, 478 a minute. The best run before the change managed 275 a minute.

Reading the text itself is not the limit. 454 screenshots already on the Mac, read 2 at once: 14 a second; 4: 25; 8: 36; 16: 47; 32: 50. `pool` reads at most the core count minus four at once (8 here), because with 32 every thread of the shared pool sat in Vision and the rest of the job (downloads handing over, timeouts, saving) stopped getting a turn: a 45-minute read on the library ended with 13 minutes of nothing. With the cap, a 20-minute read never paused inside `pool`; its pace was then set by iCloud, whose download operations took a median of 17 to 27 s that night against 1.4 s earlier.

Photos keeps every copy it downloads.

## A first index on a phone

How soon a first index makes photos searchable, through PoolKit's `PhotoIndex` in an iOS app: an iPhone 17 Pro Max, a Photos library of about 50,650 items, a Release build, the model already compiled (warm), a fresh index each run. PoolKit 0.5.6 listed and saved the whole library before it embedded anything; 0.5.7 embeds the first photos while the rest are listed, newest first. Four runs of each, 11 December 2026:

| | 0.5.6 | 0.5.7 |
|---|---|---|
| First photos searchable | 15.3 to 17.7 s | 0.8 to 1.6 s |
| Newest 1,000 photos searchable | 21.9 to 24.2 s | 8.4 to 9.1 s |

The whole library takes as long as before: the change moves the first results earlier, not the end.

## Background wakes

How much a short background wake gets done, so a change to the pass can be compared. `pool bench --background 1,2,4,8,0 --count 3000` indexes 3,000 generated 1536 × 1152 JPEGs (kept in a temp folder between runs) through PoolKit's `PhotoIndex` with an iPhone's settings: one encoder that never uses the GPU, 10 workers per lane. Each budget runs on a fresh index after the model is loaded once, and is cancelled when its time is up; 0 runs to the end, then one more pass with nothing to do. Two runs each on the Mac above, 30 November 2026, other work running beside them:

| Budget | Photos per granted second, before the one-writer change | After | Cancel to return, before | After |
|---|---|---|---|---|
| 1 s | 96, 144 | 144, 96 | 45, 94 ms | 163, 12 ms |
| 2 s | 192, 192 | 192, 168 | 5, 5 ms | 218, 25 ms |
| 4 s | 204, 204 | 204, 180 | 5, 6 ms | 13, 25 ms |
| 8 s | 210, 204 | 192, 192 | 6, 56 ms | 16, 11 ms |
| to the end | 210, 201 | 206, 205 | | |
| a pass with nothing to do | 132, 265 ms | 166, 147 ms | | |

- **Yield did not change** beyond run-to-run noise: a batch is 48 photos, so a 1 s budget commits two or three batches.
- **Cancel to return now includes closing the database**: the pass returns only once its writer has let go, after SQLite's checkpoint on close, and nothing is written after the cancel. Before, the pass could return while an encoded batch was still to be written.
- **A pass with nothing to do never loads the model**, before and after.
- The first model load at a new path took 28 s (27.7 and 27.9 s), as the Neural Engine specialises the model; later loads took 0.1 s.

## Labellers

Three decision models were compared as labellers for [`pool label`](labels.md), on 300 public screenshots from the intent benchmark's controlled-source slice (five surfaces, 60 each):

| Decider | Runs on | Right | Tokens a photo | Per 1,000 photos | Seconds a photo, 4 at once |
|---|---|---|---|---|---|
| **Clef-flash, 9B (`clef-flash`)** | Cloudflare Workers AI | 95.3% | 489 | **$0.02** | 0.13 |
| Clef, 27B (`clef`) | Cloudflare Workers AI | 95.3% | 489 | $0.12 | 0.19 |
| Jev (`jev`) | TypeSafe | 96.0% | 1,023 | $0.04 | 0.09 |
| Clef-flash, 4-bit (`clef-local`) | this Mac, Ollama | not measured here | | free | about 1.3 |

The three remote ones are level: 2 photos out of 300 apart. Clef-flash is the pick for cost. Remote deciders upload each photo at 640 px and need `--accept-upload`; `clef-local` uploads nothing.

## People

Measured on a MacBook Pro with an M4 Pro and 24 GB, macOS 27.2.1, on 19 November 2026. [People](people.md) says how faces are found, gated and grouped.

### Which face vector

Each vector was tried twice: on public portraits, where every face is known, and on a sample of a real library, where grouping has to hold up.

**Public portraits.** 46 photos of 4 public figures from Wikimedia Commons; the 25 with exactly one face give 67 pairs of one person and 233 pairs of two. "Right" is the share of pairs on the right side of the best single threshold. "Ranking" is how often a pair of one person is more alike than a pair of two people (0.5 is chance). Every run gave the same scores. The times are the middle of five runs, which stayed within 0.3 ms of each other on the Neural Engine and the CPU for SFace and within 0.5 ms for AuraFace.

| Vector | Right | Ranking | Size | A face on the Neural Engine | On the CPU | On the GPU |
|---|---|---|---|---|---|---|
| macOS's own face vector | 95.7% | 0.952 | in macOS | 2.8 ms (macOS picks the engine) | | |
| **SFace, 8-bit weights** | 97.7% | 0.952 | **9.8 MB** | **0.9 ms** | 2.3 ms | 4.8 ms |
| SFace, 16-bit weights | 97.7% | 0.951 | 19.3 MB | 0.9 ms | 2.4 ms | 2.8 ms |
| AuraFace v1, 8-bit weights | 96.7% | 0.981 | 65.6 MB | 2.6 to 5.7 ms | 10.3 ms | 29 ms |
| AuraFace v1, 16-bit weights | 96.7% | 0.981 | 130.6 MB | 2.7 ms | 10.4 ms | 7.3 ms |
| Vision's general image vector of the face crop | 82.7% | 0.729 | in macOS | 4.5 ms (macOS picks the engine) | | |

The times are for the vector alone, after Vision has found the face. 8-bit weights cost nothing measurable in accuracy for either model.

**A real library.** 5,389 photos exported at 1,600 px: every photo of five of the six people named in Photos, a third of the owner's, and 1,500 photos from the People auto album that carry no name. They hold 7,579 faces. A face counts as known when its photo is listed for exactly one named person and holds exactly one face of any size: 2,323 faces of 6 people. Each vector was grouped with its own tuned settings; what the person said was left out. Every score came out the same twice.

| Vector | Known faces in a group | Pair precision | Pair recall | B-cubed precision | B-cubed recall | Groups a person is spread over (middle, most) |
|---|---|---|---|---|---|---|
| **macOS's own face vector** | 98.2% | 0.996 | 0.936 | 0.997 | 0.948 | 1.5, 5 |
| SFace | 94.0% | 0.996 | 0.840 | 0.993 | 0.850 | 2.5, 6 |
| AuraFace v1 | 93.4% | 0.995 | 0.841 | 0.993 | 0.850 | 1.5, 10 |
| Vision's general image vector | 69.2% | 0.338 | 0.430 | 0.572 | 0.413 | 5, 14 |

Pair precision is the share of pairs sharing a group that are one person; pair recall the share of one person's pairs that share a group. B-cubed asks the same two questions per face and averages.

Photos' own assignments are the truth here, so a face Photos filed under the wrong person counts against a right grouping. Counting a photo only when it holds a single face of any size matters: when a second, small face in the picture went unnoticed, the listed person was sometimes the other one, and the same groupings scored 0.95 on precision instead of 0.996.

**The Photos library itself.** The signed build read the 5,750 photos of that library that are stored on this Mac (23,233 more are only in iCloud and were left out) and found 7,139 faces. Here a face counts as known when Photos names it and its centre lies inside one of pool's face boxes: 4,172 of the 4,321 faces Photos names in those photos, of 6 people. With macOS's vector and the default settings, twice with the same result:

| Known faces in a group | Pair precision | Pair recall | B-cubed precision | B-cubed recall | Groups a person is spread over (middle, most) |
|---|---|---|---|---|---|
| 98.4% | 1.000 | 0.938 | 1.000 | 0.953 | 1, 3 |

Neighbours anywhere from 0.78 to 0.86 alike keep the precision at 1.000; at 0.76 two people chain into one group (0.57). The pass found 50 groups, 7 of them people Photos names and 40 more with five faces or more that nobody has named. Through the derived people, the 6 named people are in 8,798 photos where Photos files 8,689 under them: 109 more, from the photos read so far. The 5,750 photos took 50 s through PhotoKit, 9 ms a photo, on a busy Mac.

Photos keeps a named face's centre in the upright photo. Turning it by the photo's EXIF orientation as well matched 42% of the named faces to one of pool's boxes; leaving it as it is, 97%.

What follows from it:

- On the Mac, macOS's own vector is the default: nothing to install and the best recall. SFace is the fallback.
- An app on iOS cannot use macOS's vector. **SFace with 8-bit weights is the one to ship**: 9.8 MB, 0.9 ms a face, the same precision as macOS's vector and 0.10 less recall, which shows as a person spread over one more group.
- AuraFace v1 ranks pairs of public portraits better (0.981 against 0.952) but grouped this library no better than SFace at seven times the size and three times the time, so it does not earn a place as a download on this evidence.
- Vision's general image vector cannot group people: at every threshold it either joins different people or scatters one person over many groups.

### What the grouping rules are worth

On the same sample with macOS's vector, changing one rule at a time:

| Rule | Without it | With it |
|---|---|---|
| Only faces of capture quality 0.4 and up shape groups | With 0.2 and up, the two largest people chain into one group when neighbours are 0.80 alike: pair precision 0.54 | They stay apart at 0.80: pair precision 0.996 |
| A core face needs a fifth of its best-connected neighbour's neighbours | With quality 0.2 and up, the same chain at 0.80: pair precision 0.54 | 0.996 at 0.80 |
| Faces that fail the gate join the group they are clearly closest to | 56% of known faces are in a group: pair recall 0.31 | 98% are: pair recall 0.94, precision unchanged at 0.996 |
| Groups merge only when their centres are 0.93 alike | At 0.80, different people merge: pair precision 0.37 | At 0.85 and above nothing wrong merges |

With both of the first two rules the two people chain at 0.76 and stay apart at 0.78. The default, 0.84, sits 0.06 above that.

### How long it takes

The face pass over the 5,389 sample photos (files on this Mac, 7,579 faces), each model run twice on a fresh index while another job was using the Mac: 23 and 38 s with macOS's vector, 25 s both times with SFace, 33 and 44 s with AuraFace v1. That is 4 to 8 ms a photo, most of it decoding the photo and Vision finding the faces. Grouping the 3,678 good faces takes 0.14 s with macOS's 128 numbers a face and 0.47 s with AuraFace's 512.

Handing the face's pixels to Core ML in place matters: building the input from a copied array first added 3 ms a face, four times SFace's own time.

## Watch bars

PoolKit's watch presets for SigLIP 2, measured on 8 December 2026 on the same Mac with `pool` 0.2.2 (the same export and signature as PoolKit). COCO val2017's 5,000 images, whose labels name every one of 80 kinds of object they show, were indexed as a folder in a data folder of their own. Every class was searched by its name as typed (`pool search "<class>" --no-hybrid --limit 10000 --format json`), which gives each image's cosine similarity. An image is a match for a class when COCO labels it with that class. Each preset is the lowest bar at which that share of matches, pooled over every class and image, is right:

| Preset | Bar | Right matches | Matches found | Wrong matches per 1,000 images |
|---|---|---|---|---|
| `.strict` | 0.100 | 91.3% | 24.9% | 0.86 |
| `.standard` | 0.085 | 79.8% | 37.7% | 3.5 |
| `.loose` | 0.065 | 54.1% | 60.7% | 18.8 |

What to take from it:

- The bars before PoolKit 0.5.0 (0.16, 0.13, 0.10) almost never matched: at 0.16, 74 of the 80 classes found nothing, and at 0.13 a watch found 4.8% of the images it should.
- "a photo of a <class>" found fewer matches than the class name alone at every preset.
- The share of right matches depends on how common a subject is, 3.7% of COCO's images per class: a rarer subject has fewer right matches at the same bar. Wrong matches per 1,000 images transfer better to a library.
- COCO is not a phone's library: it has no screenshots, receipts or documents.

## Measure it yourself

The speed numbers can be repeated with `pool` alone, as below. The accuracy numbers were scored by scripts and datasets that are not part of this repository.

```bash
pool bench --model metaclip2-b16
```

```bash
POOL_DATABASE=/tmp/pool-scratch.sqlite pool index --no-icloud
```

That is one cold pass into a scratch index. Delete the scratch file between runs.

```bash
pool bench --count 30 --icloud image:1024:12,resource:1024:12
```

```bash
pool bench --faces <folder with one subfolder per person> --face-model-folder <converted model folder>
```

```bash
pool people score --truth faces --link 0.80,0.84,0.88
```

`pool bench --faces` scores every face vector on a labelled folder and times each converted model on every compute unit. `pool people score` groups the index's faces in memory with each setting and scores the groups against known faces: `--truth faces` takes the faces Photos names by where they are, `--truth photos` the photos Photos lists for one person that hold one face, and `--truth folders` a folder source's subfolders. Both print counts and scores only.

`--icloud` takes `strategy:short side:at once` entries and downloads `--count` photos for each. `pool models check <id>` repeats an install's comparison with the original model and re-times the engines.
