<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/header-dark.png">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/header-light.png">
  <img alt="Pool: search your Mac's photos from the terminal" src=".github/assets/header-light.png" width="100%">
</picture>

`pool` searches the photo library on your Mac by what the photos show, when and where they were taken. It runs on the Mac: your photos are indexed locally and nothing is uploaded unless you ask for it.

It is built for agents and scripts first. Piped output is JSON, every error says what to run next, and `pool skill` prints the guide an agent needs.

```bash
brew install ram-company/tap/pool
pool permissions request     # once: the macOS Photos prompt
pool index                   # about 3 minutes for 50,000 photos on the Mac
pool search "two people on a beach at sunset" --limit 3
```

```text
#  date              kind   score  place              id
1  2025-08-14 19:42  photo  0.142  Lisbon, Portugal   8C1F0A52-…/L0/001
2  2024-07-02 20:15  live   0.137  Batumi, Georgia    41D7E9B3-…/L0/001
3  2025-08-14 19:44  photo  0.131  Lisbon, Portugal   F03A6C18-…/L0/001
3 shown, ranked from 49656 photos
```

The rows above are an example. A search over 49,000 photos takes 0.14 s.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/ram-company/pool-cli/main/install.sh | bash
# or
brew install ram-company/tap/pool

npx skills add ram-company/pool-cli    # the skill, for your coding agent (needs Node.js)
```

The script installs into `~/.local` without sudo (`POOL_INSTALL_PREFIX` picks another place) and installs nothing unless the download matches its checksum and is signed by Random Access Memories Co. Every release is notarized by Apple.

You need a Mac with Apple silicon on macOS 26 or later; CI builds, tests and runs `pool` on macOS 26 itself. The first signed release is not out yet; this line installs it once it is. To build from source, follow [Build and install](AGENTS.md#build-and-install).

`pool permissions request` shows the macOS Photos prompt for Pool CLI once. Reading the people you named in Photos, and faster indexing, also need Full Disk Access for Pool CLI, the small app `pool` runs inside so that macOS can show its name and icon. `pool doctor` says when either is missing and what to run: `pool permissions request` the first time, or the command that opens the right list in System Settings once macOS has an answer on record, with the path to add for Full Disk Access. On a Mac whose management profile blocks Photos access it says so and has no command to offer.

`pool doctor` checks access, the model, the index and the background service, and gives the fix for anything missing.

## Search

```bash
pool search "a dog on a beach" --from 2024-06-01 --to 2024-09-01
```

```bash
pool search "street food" --place Tokyo --photo
```

```bash
pool similar <id>
```

```bash
pool search --category receipt --limit 20
```

- **Text** is a short caption of what you want to see. Several wordings in one search beat one long query.
- **Filters** narrow by date, place, kind (`--photo`, `--video`, `--screenshot`), album, person, event, favourites and more. `pool search --help` lists them.
- **Place names** need a one-time 47 MB download: `pool places install`. Coordinates (`--near`, `--bbox`, `--areas`) work without it.
- **Auto albums** sort photos into People, Food, Nature, Document, Receipt and others. `pool categories` lists them.
- **`pool sheet <ids…>`** renders a contact sheet to look at, and **`pool export <ids…> --out <dir>`** writes a JPEG of each.
- **Changes** are by photo id: `pool delete`, `pool favorite`, `pool hide`, and `pool albums create`, `add`, `remove`, `move`, `rename` and `delete`. A delete or a hide only previews until you add `--yes`, and macOS then asks you once more at the Mac. Deleted photos go to Recently Deleted. [Changing the library](.docs/changes.md) has the rest.

## For agents and scripts

- **JSON when piped.** One document per command: `{schema, success, data, next}`. `--json` forces it in a terminal.
- **Errors are specific.** Each has a stable code, a hint, and the commands that fix it in `next`. A wrong place, album or person name is an error, never an empty result, and so is a flag that could do nothing.
- **Suggestions say when they need you.** A `next` entry marked `writes: true` changes something or needs you at the Mac, such as the Photos prompt or the background service, so an agent asks before running it.
- **Ids chain.** `--format ids` prints one id a line: `pool sheet $(pool search "a dog" --limit 12 --format ids)`.
- **Exit codes:** 0 ok, 1 error, 3 Photos access, 4 still indexing, 64 bad arguments, 130 cancelled.
- **It never prompts** and never waits longer than a tool call. Slow work is opt-in. Before a delete or a hide macOS itself asks you, at the Mac.
- **Nothing is uploaded** without your agreement: `--accept-upload` on the command, or, for a remote model, on its install, which saves the agreement for that provider's host. No suggested command ever adds that flag.

```bash
npx skills add ram-company/pool-cli
```

installs the skill for Claude Code, Codex, Cursor and other coding agents (it needs Node.js). It asks the installed `pool` for its guide, `pool skill`, so the agent always reads the one that matches your version.

In Claude Code you can install it as a plugin instead:

```text
/plugin marketplace add ram-company/pool-cli
/plugin install pool@pool
```

```bash
pool commands --summary
```

lists every command with its options, whether it writes or can upload, and every error code with its exit code, in about 20 KB.

## Keep the index current

```bash
pool service install
```

runs the indexer in the background from login. It picks up new photos as the library changes, and a pass with nothing new takes 2 s. `pool index` is safe to stop and run again, and search works on a partial index with `--partial`.

## Speed

Measured on a MacBook Pro with an M4 Pro and 24 GB, on 17 November 2026.

| Model | Screenshot accuracy (kind / app) | Photos indexed per second | Licence |
|---|---|---|---|
| **SigLIP 2 B/16 (`siglip2`), the default** | 54.9% / 73.2% | 361 | Apache 2.0 |
| MetaCLIP 2 B/16 (`metaclip2-b16`) | 60.4% / 83.6% | 429 | CC BY-NC 4.0 |
| SigLIP 2 So400m/16 (`siglip2-so400m-256`) | 71.5% / 86.8% | 59 | Apache 2.0 |

Stay on the default unless you mostly search screenshots: no model beat it on camera photos. Text search takes 0.14 s and finding similar photos 0.04 s, both over 49,000 photos. [Benchmarks](.docs/benchmarks.md) has every number and how it was measured.

## Privacy

- The index, models and place files stay in `~/Library/Application Support/Pool`, the settings in `~/.config/pool/config.json`. The index holds each photo's details and one vector per photo, never its pixels.
- `pool` has no account. It goes online to fetch the default model, Pool's own photo category file from Hugging Face (once, pinned by revision and checksum), the place data when you install it, an optional model you install, and to send anonymous usage counts.
- The usage counts are one small event per command: the command, the options used by name, how it ended and its exit code, how long it took, whether the output went to a terminal, pool's and macOS's versions, the Mac's processor type, a random id and the time of the event, and a random install id. Never a search text, a path, a photo or a name. `pool telemetry` shows exactly what is sent; `pool telemetry disable` or `DO_NOT_TRACK=1` turns it off. [Telemetry](.docs/telemetry.md) lists every field. PoolKit, the SDK, sends nothing.
- A photo leaves the Mac only for a remote model, describer or decider you chose, after you agreed with `--accept-upload`. A remote model's agreement is saved for its provider's host when you install it, so every photo it indexes from then on goes to that host, the background service's included. No suggested command adds that flag.
- Provider keys live in a file only you can read, `keys.json` in pool's data folder, never in the settings file. `pool` never asks the Keychain, so macOS never prompts for them.

## Limits

- Apple silicon Macs on macOS 26 or later only.
- It reads the system Photos library and the folders you add, not other Photos libraries.
- Jobs that need a photo at full size (`--read-text`, `--describe`) first download the photos that are only in iCloud: on a 49,000-photo library, `--read-text` read 478 a minute.
- Place names cover towns of 500 people or more; a neighbourhood is known only where it has an outline.
- Text in photos is read with Apple Vision, which reads Latin and Cyrillic scripts but not Georgian.

## Uninstall

```bash
pool uninstall          # lists what would go and changes nothing
pool uninstall --yes    # removes the index, models, names, settings, keys, logs and the background service
```

It removes only what pool wrote: other files in its folders stay. With Homebrew, an upgrade or `brew uninstall pool` keeps your index and the names you gave people; run `pool uninstall --yes` before `brew uninstall pool` to remove everything.

## Documentation

- Compare [models and engines](.docs/benchmarks.md), and re-run the speed measurements.
- Install an [optional model](.docs/models.md), or add one of your own from a folder.
- Search by [place name](.docs/places.md), and see how names are matched.
- [Change the library](.docs/changes.md): delete, favourites, hidden photos and albums, and how a change is taken back.
- Browse [auto albums](.docs/albums.md).
- Group the faces in your photos into [people](.docs/people.md), name them, and search by who is in a photo.
- Rank by the [text in photos](.docs/descriptions.md) as well as the image with `--hybrid`.
- Ask a decision model to [label](.docs/labels.md) photos with your own labels.
- Change [settings, providers and keys](.docs/settings.md).
- What [telemetry](.docs/telemetry.md) sends, and how to turn it off.
- Read [AGENTS.md](AGENTS.md) before changing the code: it holds the rules and the reason for each.

## Credits

Place outlines © OpenStreetMap contributors, via Overture Maps Foundation, under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/); they include geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). Place names © GeoNames (CC BY 4.0). The default model is Google's SigLIP 2 (Apache 2.0).

## Licence

`pool`'s source code is licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE).

`pool` links PoolKit, Pool's search engine. PoolKit is not open source. It comes as a prebuilt binary under its own terms, and those terms do not allow using PoolKit or `pool` to build search into another product or service without a PoolKit licence. Contact licensing@pool.day.

Contributions are accepted under the Apache License 2.0; [CONTRIBUTING.md](CONTRIBUTING.md) says how. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists the licences of the software, models and data `pool` uses.
