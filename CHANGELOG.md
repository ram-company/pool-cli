# Changelog

Each release of `pool` has a section here, newest first. A release's notes on GitHub are its section, the lines under `## <version>`.

## 0.2.19

- `pool` is built with PoolKit 0.7.2 (adds `PoolConfig.standard(directory:modelDirectory:searchesText: false)` for a 93 MB image-only model install). Nothing changes in what `pool` does, and the index's format on disk is the same.

## 0.2.18

- `pool` is built with PoolKit 0.7.1 (adds `IndexOptions.readsFaces`, `PhotoIndex.person(containing:)`, `PhotoIndex.index(in:)`, Debug-build face speed warning, and macro-free `PoolKit` builds). Nothing changes in what `pool` does, and the index's format on disk is the same.

## 0.2.17

- `pool` is built with PoolKit 0.7.0 and its platform package for it. PoolKit 0.7.0 keeps the parts only `pool` uses out of its public API. Nothing changes in what `pool` does, and the index's format on disk is the same.

## 0.2.16

- `pool` is built with PoolKit 0.6.5, with the fixes its release notes list. The index's format on disk is unchanged.
- The Claude plugin installs in one line, `/plugin install pool --marketplace ram-company/pool-cli`, and its skill covers setup, search, sheets and privacy, and when to ask the person. A hook puts any `pool` command that carries an agreement flag (`--yes`, `--accept-upload`, `--accept-license`, `--ask-again`) to the person before it runs, in every permission mode.
- A `pool index --watch` or background service that ran for more than a day no longer loses the usage counts waiting with it: a run's length is sent as a day at most, which is the most the collector takes, and events kept by an earlier version are bounded the same way.
- `pool config show` lists `telemetry.enabled` with the other settings.
- `pool config set telemetry.enabled false` forgets the install id and what was waiting to be sent, as `pool telemetry disable` does. The settings file is now written the way the keys file is: readable only by you from the moment it is created.
- `pool label` takes the filters, `--limit`, `--offset`, `--sort` and `--distinct`, and no longer offers the search-only options (`--min-score`, `--not`, `--hybrid`, `--no-hybrid`, `--partial`), which it ignored. It stops with the decider's error when the decider failed every photo it was asked about the same way, also when some photos of the page could not be loaded.
- `pool service uninstall` fails, with the reason, when the service could not be stopped or its file could not be removed. Before, it said it had removed the service either way.
- `pool uninstall --yes` stopped by SIGTERM or SIGHUP exits with that signal's code (143 or 129), as every other command does, instead of 130, and no longer says Ctrl-C stopped it.
- `pool doctor` with a settings file it cannot read reports that once, with `pool config path` as the fix. Before, it suggested `pool config unset search.model`, which fails on the same file, and reported the error a second time under `index`.
- `pool search --understand` with an option whose value is the search text, as in `pool search --understand paris --place paris`, keeps that option's value in the command it suggests. Before, it removed the value instead of the search text.
- `pool uninstall` removes a save of the keys, telemetry or change-log file that was stopped before it wrote anything, and the empty folder a face model program's session makes, instead of keeping the data folder for them.
- The background service's log starts again past 10 MB and keeps the one before as `index.log.1`, which `pool uninstall` removes too.
- A sheet stopped with Ctrl-C ends as cancelled and writes no file. Before, it wrote a sheet of grey cells and exited 0.
- `pool people review` reads everyone once per card instead of four or five times, so the next card comes sooner on a large library.
- An areas file with a polygon that has holes, or with a `radius` that is not a positive number, is refused. Before, photos inside a hole counted as inside the area, and a negative radius was used as given.
- `pool index --people --face-model feature-print` is refused. That model is only the benchmark's baseline: its vectors were never grouped.
- A value outside its choices for `--sort`, `--orientation`, `pool bench --images` and `--units`, or `pool people score --truth`, is refused as the line is read, with the values listed, like every other option that takes one of a few words.
- `POOLKIT-TERMS.md` describes PoolKit as `pool` is built with it now, from its source, instead of the prebuilt libraries earlier versions downloaded.

## 0.2.15

- `pool search` takes less time on a large index: with PoolKit 0.6.2 it reads the index row by row and looks up a photo's id only once the photo is among the best matches. The results are the same.
- `pool index --watch` and the background service wait a whole interval after each pass. Before, a pass that took longer than the interval, or a Mac that slept through one, was followed by another pass straight away. A change in the Photos library during a pass still starts the next pass as soon as the change has settled.
- SIGTERM and SIGHUP stop a command the way Ctrl-C does: the work is cancelled, a reader of JSON gets the `cancelled` error document, and the exit code is the signal's own (143 for SIGTERM). This is how `launchctl` stops the background service and how `timeout` ends a command. Before, the process was killed where it stood. Work that a cancel cannot reach, such as `pool keys set` still reading its pipe, ends 10 seconds after the signal, and a key that arrives after the signal is not saved.
- `pool search`, `similar`, `events`, `places`, `categories`, `changes` and the settings commands start sooner: they read only the index and pool's own files, so they no longer relaunch themselves to hold the Photos grant. With `--areas` they still do, since the file may be in a folder macOS guards.
- `pool config set search.model` refuses a model that is not installed, as `pool models use` does (the built-in model, which `pool index` installs, is always accepted), and `pool config set` and `unset` of `search.model` restart the background service on the new model. Before, the service went on indexing with the old one while searches asked for the new one.
- A settings file with `search.encoders` outside 1 to 3 is refused as `config.invalid`, as `pool config set` already refused it.
- Requests to a remote model, decider or describer fail at once when the server cannot be reached (an Ollama that is not running, a wrong host), instead of retrying for 15 seconds. A timeout or a dropped connection is still retried, and so are 429 and 5xx answers. `pool label` stops with the decider's error when it failed every photo of a page the same way, instead of printing one error line per photo and exiting 0; photos that could not be loaded are still lines with an error.
- `pool people review` prints the commands it ran with `--person`, the spelling the help shows, instead of the older `--from`.
- `pool people sheet` refuses more than 24 groups or people. Past that, the faces it listed named cells the sheet did not have.
- `pool service status --json` says whether the service is `running`, as the table does.
- `pool changes --format ids` prints each change's id instead of its date.
- `pool uninstall` also removes the pictures a face model program was handed and the photos `pool bench --background` generates, and a face model program's session removes the pictures a killed one left.
- The install's timing runs of a model are no longer counted as uses of `pool models time-text` in the usage counts.

## 0.2.14

- A folder removed with `pool sources remove` while `pool index --watch` or the background service is running stays removed, and a folder added meanwhile is read at the next pass. Before, the removed folder's photos came back and the new folder waited for a restart. A running watcher also picks up `search.encoders` and `service.power` changed with `pool config set`.
- A watching `pool index` or the background service no longer stops when Photos access is missing or a folder cannot be read. It goes on with the other sources, keeps the photos of the one it left out, names it under `problems`, and reads it again once it can. `pool index` run once still fails as before. This was tested with a source that refuses access, not by changing a real Photos permission.
- A folder that was replaced by a link to another folder is refused instead of being read as that other folder.
- `pool index --remote-workers=-1` is refused as a bad argument (exit 64) instead of crashing the pass. `pool index` also refuses a `--remote-workers` above 1024, a negative `--limit` and an `--interval` below 1. `pool export --size` and `pool bench --count` take 1 or more, and `pool service install --encoders` takes 1 to 3.
- `pool index --encoders` still runs with 1 to 3 encoders whatever number it is given, so a background service installed with another number keeps working. A service installed with `--encoders -1` could not start at all; it now does.
- `pool sheet --cell` takes 64 to 1024 pixels. Smaller values wrote a sheet of a few pixels and larger ones could run without ending.
- `pool index --videos --limit N` samples every video the filters leave in. `--limit` counts only the photos embedded; before, it also capped the videos.
- `pool index --retry-failures --videos` no longer forgets the photos that failed again in the same run.
- `pool index --watch` that the power setting pauses runs none of the opt-in jobs until a pass goes on. Before, `--videos` could still download and sample videos during the pause.
- `pool` is built on PoolKit 0.6.1, which also keeps a pass running when it is handed a worker count below zero. Its other fixes are for apps that use PoolKit directly. The index's format on disk is unchanged.

## 0.2.13

- `pool` is built on PoolKit 0.6.0. Nothing changes in its commands, their output, the settings or the index. PoolKit's new Profile is not part of `pool`.

## 0.2.12

- `pool` is built on PoolKit 0.5.10. Nothing changes in its commands, their output, the settings or the index.

## 0.2.11

- `pool` is built on PoolKit 0.5.9. Nothing changes in its commands, their output, the settings or the index.

## 0.2.10

- `pool` is built on PoolKit 0.5.8. Nothing changes in its commands, their output, the settings or the index.
- `pool index --people` and `pool index --read-text` read a run of the newest 1,000 unread photos at a time, the ones on this Mac first within each run, so a recent photo only in iCloud is no longer read after every older photo on this Mac.

## 0.2.9

- `pool` is built on PoolKit 0.5.7.
- The first `pool index` of the Photos library embeds photos while the library is still listed, newest first, so the newest are searchable before the listing ends. The whole library takes as long as before.
- The index's format on disk changes. An index from an earlier `pool` is updated the next time it is indexed, and an index this `pool` has opened no longer opens in an earlier one (`index.newer_index`).

## 0.2.8

- `pool` is built on PoolKit 0.5.6. Nothing changes in its commands, their output, the settings or the index.

## 0.2.7

- `pool` is built on PoolKit 0.5.5. Nothing changes in its commands, their output, the settings or the index.
- `pool index --read-text` reads the newest photos first.

## 0.2.6

- `pool` is built on PoolKit 0.5.4. Nothing changes in its commands, their output, the settings or the index.
- `pool index --people` and `pool index --read-text` read the photos on this Mac first and the photos only in iCloud after, so the photos already here are done before the first download.

## 0.2.5

- `pool` is built on PoolKit 0.5.2. Nothing changes in its commands, their output, the settings or the index.

## 0.2.4

- `pool` is built on PoolKit 0.5.1. Nothing changes in its commands, their output, the settings or the index.
- Faces are grouped into people again once, the next time `pool index --people` groups them: PoolKit 0.5.1 keeps apart the faces you said differ in a new way. The ids of groups nobody named, such as `g12`, can change then.

## 0.2.3

- `pool` is built on PoolKit 0.5.0. Nothing changes in its commands, their output, the settings or the index.
- `pool index --people` reads faces from the newest photos first, so the people in recent photos come first.
- The first download of the search model reports its bytes as they arrive.

## 0.2.2

- `pool` is now built, signed and released from this repository, `ram-company/pool-cli`; earlier releases were built in a private one. Nothing changes in what `pool` does: every command, its output, the settings and the index are the same as in 0.2.1.

## 0.2.1

- `pool` now builds PoolKit and the platform package from their public sources, `ram-company/pool-kit` and `ram-company/pool-kit-spi`; 0.2.0 linked a prebuilt copy of both. Nothing changes in what `pool` does: every command, its output, the settings and the index are the same, and an index made by 0.2.0 is used as it is.
- Building `pool` from source needs this repository alone: `swift build` fetches both packages at the versions `Package.swift` names.

## 0.2.0

- Contract change: once `pool index --read-text` has read text in any photo, `pool search` with text ranks by the words in the photos and the image together, as `--hybrid` does; before, it ranked by the image alone unless `--hybrid` was given. Photos with read text then carry `fusion` and are ordered by it, `score` stays the image's similarity, so scores are no longer in order, and `data.filterCoverage` says how many photos are still unread. The new `--no-hybrid` ranks by the image alone, for callers who compare scores or search for a kind of screen. `--hybrid` stays, and ranks by words before any text was read too. An index without read text, and `pool similar`, rank as before.
- `pool service` now pauses its passes in Low Power Mode and when the Mac is hot; a later pass goes on from where it stopped. `pool config set service.power` chooses `pause-on-low-power` (the default), `only-while-charging` or `always`; a `pool index` you run yourself ignores it. A pass the setting stopped says why in `paused` of `pool.index/1`, a field that is left out otherwise.
- Contract change: `pool show` with some ids the index does not hold shows the others, lists the unknown ones in `data.missing` and counts them on stderr. It fails with `not_found` only when it holds none of them; before, one unknown id failed the whole batch.
- Contract change: an `--offset` out of range is `query.offset_out_of_range`, beside `query.limit_out_of_range`; before, it was `query.invalid_argument`. Both say the bounds and the number given, and every listing's `--help` gives the bounds: `--limit` 1 to 10000, `--offset` 0 to 100000. `--limit -5` is now a number out of range instead of "Missing value".
- Every command that takes photo ids reads them from stdin, one a line, when given `-`: `pool search … --format ids | pool show -`. Ids with spaces, such as a folder photo's path, pass whole.
- A listing printed as a table, or with `--format ids` or `ndjson`, says on stderr when it left items out: a table ends with how many it showed of how many, and every text format prints the `next:` command for the next page. Search with `ids` or `ndjson` does the same. stdout is unchanged. `pool changes` with nothing to list says so.
- Every error code carries a `hint`, as the guide promised; `io`, `config.invalid`, `storage`, `cancelled` and a few others had none.
- `pool doctor` calls an empty index a warning and offers `pool index`, and names photos no pass could read with `pool index --retry-failures`.
- A face model of your choosing: name a program that speaks `pool-faces/1` under `faceModels` in pool's settings file, then `pool people models install <id> --accept-license` and `pool index --people --face-model <id>`. pool runs the program once per pass and hands it each photo as a picture, never Photos itself; the program sees your photos. Its errors are `people.connector_missing`, `people.connector_failed`, `people.connector_timed_out` and `people.license_not_accepted`. A face model no longer needs a copy of pool built with it.
- `pool` alone in a terminal shows a welcome screen: Pool's wordmark on the water, what pool does and the first three commands. Piped or redirected, it prints the help as before, the same as `pool --help`. It follows `NO_COLOR`, keeps to the terminal's own background and fits narrow windows.
- `pool --help` and the guide say how to try pool on a folder of its own with `POOL_DATA` and `POOL_CONFIG`, and `pool sources add --help` says Photos joins only an index with no source yet.
- An empty search names what could find more: the job a `--words`, `--creator`, `--hybrid` or `--alone` filter waits on, and the same search without a `--min-score` that left nothing.
- `pool keys remove` says when there was no key to remove. `pool people review` is marked in `pool commands --summary` as a command that needs the person.
- `--from 2024/06/15` is refused like any other date that is not YYYY-MM-DD, `--from` after `--to` no longer reads as an invalid date, and a change on a folder's photo says pool only reads folders.
- The guide's speed figures are the measured ones, and it says what an outline-only place name and a shared album title return, and to always give `pool sheet` an `--out`.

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
