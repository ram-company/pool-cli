# Changelog

Each release of `pool` has a section here, newest first. A release's notes on GitHub are its section, the lines under `## <version>`.

## 0.1.3

- A search result carries what pool knows to check it without `pool show`: its category, traits, keywords, whether it has text, and with `--words` or `--hybrid` the piece of text that matched.
- Searches, `pool events` and `pool places` list what each `--place`, `--person`, `--album` and `--category` name was taken for, also when nothing matched.
- With `--hybrid`, a result with words also carries `fusion`, the value that ordered it; `score` stays the image similarity.
- Every listing takes `--limit` and `--offset`, including `pool people`, `pool albums`, `pool sources` and `pool doctor`.
- Opening one image from a folder that does not answer, such as for `pool sheet` or `pool export`, gives up after 10 seconds with `source.not_answering` instead of waiting forever; while indexing, such a photo stays pending instead of being stored as unavailable.
- `pool export` with several ids names each copy after its own photo and lists it under its own id, in the order asked; before, every copy was named and listed after the first id. `--no-icloud` exports only photos already on this Mac and lists one only in iCloud as `image.not_on_this_mac` instead of downloading it.
- The help and the guide explain that `kind` is the media type, that photo-to-photo and text scores are on different scales, and that several short English wordings in one search work best.
- Each release carries its own `install.sh`, and the README, the docs and the release notes point at that copy, and that script installs its own release unless `POOL_VERSION` names another.
- The first command that records a usage count prints, once and on stderr, what is counted and how to turn it off; the Homebrew caveats say it too.
- The default model's files are pinned in pool by address, size and checksum, so a file changed on the download server is refused.
- The README says which commands answer at once and that `pool index` waits for its whole pass, the first one downloading about 376 MB.
- The Claude Code plugin is its own small folder, so installing it no longer copies pool's whole source; its version follows pool's.

## 0.1.2

- An index pass no longer waits on a folder that does not answer, such as a folder in Documents while macOS asks someone to allow access. After 10 seconds `pool index` skips that folder, leaves its photos as they were, goes on with Photos and the other sources, and lists the folder under `problems` with the commands to try again or remove it.
- `pool sources add` refuses a folder that does not open within 10 seconds instead of hanging.
- A folder pool may not open now fails with "Cannot read …" instead of looking empty, which dropped its photos from the index.
- When the process that started `pool` ends, `pool` ends too and releases the index, so the next run no longer answers `indexing.busy`.

## 0.1.1

- Every suggested next command that changes something or needs the person at the Mac is marked `writes: true`, and the guide tells agents to ask before running one.
- `pool albums` suggests searching an album that holds photos, and no album search when none does.
- `pool --help` sends agents to the short commands summary, `pool commands --summary --json`, first.
- `pool people groups` also reports how many groups there are before its filters, the number `pool status` counts.
- Claude Code can install pool as a plugin.

## 0.1.0

- First release. `pool` indexes the photo library on your Mac, from Photos and from folders, and searches it by what the photos show, when and where they were taken. Indexing runs on the Mac and uploads nothing.
- Made for agents and scripts: piped output is JSON, every error says what to run next, and `pool skill` prints the guide.
- Install with the install script or `brew install ram-company/tap/pool`, on a Mac with Apple silicon and macOS 26 or later. Signed by Random Access Memories Co. and notarized by Apple.
