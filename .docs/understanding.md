# Understanding a search

`pool search` reads its text as words for the image model: "receipts from last spring in Tokyo" ranks photos by all six words and filters nothing. `--understand` also reads the filters the text names and says what it read. It reads exactly one text; several wordings are alternatives, which one reading cannot hold.

```sh
pool search --understand "videos of the beach from 2024" --limit 5
pool search --understand --apply-understood "videos of the beach from 2024" --limit 5
```

The first searches the text as typed and adds `data.understood`. Its `next` holds the same search with what was understood as flags, ready to run as printed: `pool search --limit 5 --video --from 2024-01-01 --to 2025-01-01 beach`. The second runs that command at once, so its results are those of the flags, and its next page replays the same flags and the same dates.

## What it reads

The rules read dates ("last spring", "in March 2024", "3 days ago", "from March to May 2025"), the places the index has photos of, media kinds (videos, screenshots, screen recordings, Live Photos), capture styles, text in the photo ("that says …"), exclusions ("without people"), favourites, sort words, auto albums and people. They read English, German and Russian, with no model and in about a millisecond.

What is `certain` is only what was measured to read safely in English: dates, places with a cue such as "in Tokyo", and media kinds. A place is certain only when every located photo has its place read (`pool places install`). Everything else is `suggested`, with a `reason`: people, text in the photo, exclusions, favourites, capture styles, sort, auto albums, names that are also words ("Nice", "Reading"), bare years and months, and anything in German or Russian, which were measured on 120 searches each. A suggestion is never applied; add its `flags` when it fits.

## What it prints

`data.understood` in `pool.search/1`:

```json
"understood": {
  "text": "videos of the beach from 2024",
  "applied": true,
  "searched": "beach",
  "flags": ["--video", "--from", "2024-01-01", "--to", "2025-01-01"],
  "candidates": [
    {"id": 1, "text": "videos", "range": [0, 6], "filter": "kind", "value": "video", "state": "applied", "flags": ["--video"]},
    {"id": 2, "text": "from 2024", "range": [20, 29], "filter": "date", "from": "2024-01-01", "to": "2025-01-01", "state": "applied", "flags": ["--from", "2024-01-01", "--to", "2025-01-01"]}
  ]
}
```

- `text` is the search text as typed; `range` is where a candidate's words are in it, in UTF-16 code units.
- `state` is `applied` (this search used it), `certain` (`--apply-understood` would), `suggested`, or `overridden` (a flag on the command decides the same filter: `--from` over a date, `--no-screenshots` over "screenshots").
- `searched` is the text the search ranked by: as typed, or what is left once the applied candidates' words are taken out. Unapplied words stay where they were typed.
- `group` marks readings of the same words that exclude each other ("last fall" read in the autumn): use one.
- `flags` say exactly what a candidate means. A date that does not fall on a day on this Mac's clock has none.

Without `--understand`, `pool search` prints exactly what it printed before. An empty answer stays empty: nothing is dropped to find something.

## How it was measured

[Benchmarks](benchmarks.md#understanding-a-search) has the numbers: on 300 English, 120 German and 120 Russian searches written and labelled blind, no applied filter hid a photo the search meant. Whether applying the filters ranks the meant photos higher has not been measured, which is why nothing is applied unless you ask.
