# People

`pool` finds the faces in your photos, groups the faces that look like one person, and lets you say who each group is. Finding, grouping and naming faces all run on this Mac: no face, vector or name is sent anywhere. `pool index --people` is still `pool index`: when the search model you installed and agreed to is a remote one, new photos are indexed there as on any other pass.

```bash
pool index --people
```

```bash
pool people groups --unnamed
```

```bash
pool people sheet g12 --out faces.jpg
```

```bash
pool people name g12 "Anna"
```

```bash
pool search --person Anna "at the beach"
pool search --person Anna --alone        # nobody else's face in the photo
```

`--alone` goes by the faces `pool` read: a photo where someone else is turned away or far off still counts, and a photo `pool index --people` has not read is left out, since nothing says who is in it. The result says when that leaves some of the person's photos out. Videos are not read for faces, so `--alone` returns photos only.

A group is `g` and its number, a face `f` and its number, and a person their name or id. People you already named in Photos are listed too, and `me` is the library's owner.

## Commands

| Command | What it does |
|---|---|
| `pool index --people [filters]` | Reads the faces in photos it has not read yet, then groups them. Screenshots are left out unless `--screenshot` asks for them. Safe to stop and run again. |
| `pool people` | Everyone with a name, named here or in Photos, with how many photos each is in. |
| `pool people groups [--unnamed] [--min-faces N]` | Groups of faces, largest first, with who each is or looks like. `totalCount` counts the groups the filters leave, `allGroups` every group, as `pool status` counts them. |
| `pool people sheet <group or person…> --out FILE` | The best faces of each on one labelled sheet, with each face's id. |
| `pool people name <group> "Name" [--merge]` | Says who a group is. A name someone already has is refused unless `--merge`. |
| `pool people merge <group or person…> --into <person>` | Says these are the same person as someone with a name. |
| `pool people rename <person> "New name"` | Changes what a person goes by; nothing else about them changes. |
| `pool people remove-face <face> --person <person>` | Says one face is not this person. |
| `pool people remove-photo <photo> --person <person>` | Says this person is not in a photo. |
| `pool people different <a> <b>` | Says two groups or people are different: never merged, never suggested as one. |
| `pool people ignore <group>`, `unignore <group>` | Leaves out a group of someone you do not care about, or brings it back. |
| `pool people undo` | Takes back the last name, rename, merge, removal or ignore. |
| `pool people review` | Goes through the unnamed groups on a full screen, one at a time. |
| `pool people models [install <id>]` | The models that tell faces apart. |

## Review on a terminal

```bash
pool people review
```

`pool people review` shows the largest unnamed group's best faces and asks who it is, then the next. When the groups are done it asks, for each group that looks like someone with a name, whether they are the same person.

| Key | What it does |
|---|---|
| `n`, or a capital letter | Starts typing a name in the blue field. The rest of a name you already have shows pale as you type: Tab takes it, and so does Right at the end of the text. Enter saves, Esc cancels. A name someone already has is asked about first: Enter again says the group is that person too. |
| Tab | When the group looks like someone with a name, their name shows pale in the field: Tab takes it. |
| `s` | Skips the group. Nothing is written. |
| `x` | Ignores the group: nobody you care about. |
| `m` | Merges the group into the person it looks like. |
| `1` to `6`, then `r` | Marks a face as someone else: it fades and its number turns red. It is taken out when you save the name. |
| `o` | Writes the group's sheet to a folder only you can read, and opens it. The folder is removed when the review ends. |
| `u` | Takes back the last answer you gave in this review, all of it (a name with the faces it took out). Earlier answers are `pool people undo`'s. |
| `y`, `n`, `?` | In the "same person?" pass: the same, different people, not sure. |
| `q`, Esc | Quits. After the last question the screen stays until you do, so the last answer can still be taken back. |

Every answer is saved the moment you give it, so quitting loses nothing. Each answer is one of the plain commands above, and they are printed when the review ends, however it ends. A name with faces marked as someone else is one save, and so is taking it back. When anything was said about people elsewhere, or the group's faces changed, since the card was read, the answer is not written and the groups are read again. A key answers what is on screen: keys typed before a card's faces appear are dropped. `--min-faces N` leaves out small groups (5 by default) and `--same` starts with the "same person?" pass.

The screen uses the terminal's own background and font, and its colours follow a dark or a light background. Pictures use what the terminal has: the kitty graphics protocol, inline images, or blocks of colour that any terminal with 24-bit colour shows. `--images kitty|iterm|blocks|none` picks one; without pictures, or in a window too short for them, `o` opens the sheet. Inside tmux it uses colour blocks. Faces on this Mac show at once; ones that have to come from iCloud fill in behind them, and Ctrl-C never waits for either. In a window smaller than 40 by 12 the review waits and takes no answer. The terminal is put back as it was however the review ends: quitting, Ctrl-C, Ctrl-Z, a closed window or a crash.

It needs a terminal. Piped, it answers `people.no_terminal` with the plain commands in `next`.

## How faces are found

Apple Vision's public requests give each face its box, landmarks, pose (roll, yaw, pitch) and capture quality. `pool` adds two measures of its own: sharpness (the variance of the Laplacian over the face at one size) and how open the eyes are (each eye outline's height over its width). Photos are read at 1,200 px on the short side.

Every face of at least 32 px is stored, with those numbers. Which faces shape the groups is decided from the stored numbers each time (`FaceGate`), so a better rule later needs no second read:

- at least 64 px,
- capture quality at least 0.4,
- turned at most 45° from the camera,
- a vector its model is at least 0.2 sure of.

A face that fails still joins a group when it is clearly closest to one. The quality rule matters most: a poorly lit or blurred face looks a little like everyone, and on the measured library a few of them were enough to chain the two largest people into one group.

## The face vector

A face becomes a list of numbers (a vector), and two faces of one person have similar vectors. The vector comes from one of:

- **macOS's own face vector** (`apple`), the one macOS makes for its Photos app: 128 numbers, nothing to install, the default where this macOS has it.
- **An open model**, converted to Core ML on this Mac: `sface` (SFace, 128 numbers) or `auraface` (AuraFace v1, 512 numbers), both Apache 2.0. `pool people models install sface` downloads the authors' weights from Hugging Face and converts them; nothing is bundled. The face is turned and scaled so the eyes, the nose and the corners of the mouth land where the model was trained to see them.

When macOS gives no vector, the pass uses an installed open model instead; with none installed it stops with `people.no_face_model`. `--face-model sface` picks one for a pass. Each vector is stored with its source and the revision its model reports. Vectors of different sources or revisions are never compared with each other: groups are made from one model's vectors, the one the last pass read with, and a new revision reads the photos again.

## A face model of your choosing

`pool` can read faces with a model it does not ship: a program of yours that you name in the [settings file](settings.md#a-face-model-of-your-own). The released `pool` starts it for each face pass and speaks with it over stdin and stdout. Names and corrections stay in `people.json`, as with every model. The first such program is `pool-faces-desertant`, in the `pool-kit-faces` package: Desert Ant Labs' Face finds the faces with its own detector and gives each a faceprint, and its `FaceLibrary` groups them.

```json
{ "faceModels": [{ "id": "desertant", "command": "/usr/local/bin/pool-faces-desertant" }] }
```

```bash
pool people models install desertant --accept-license
```

```bash
pool index --people --face-model desertant
```

`pool people models` asks each program what it is, its licence and whether its model is downloaded. `install` refuses without `--accept-license`, prints the licence and its address, and then lets the program download its model into `FaceModels/<id>` in pool's data folder; `remove` lets it delete what it put there. Face comes under Desert Ant Labs' own licence, at [license.desertant.com](https://license.desertant.com): `--accept-license` is you accepting it, and only you add it.

**The program sees your photos.** It runs as you, with everything your user may read, and `pool` does not sandbox it. It gets every picture the face pass reads, the face vectors and the groups. It does not get photo ids, file names, dates, places, the names of people or anything else about your library. What it does with what it gets is up to the program: it could keep it or send it anywhere. Name only a program you trust, from people you trust, and read its licence. Removing the entry stops `pool` from starting it.

Its vectors are stored under the entry's `id`, so renaming the entry is a new model and reads the photos again. So do a new `revision` in its hello and a changed `command` or `arguments`, so another model under the same id never mixes its vectors with the old ones. A pass starts the program once, before it waits for the index lock, and ends it when the pass ends; with `--watch` each pass reads the settings file and starts it again, so an entry you remove gets no more photos and the run stops with `config.invalid`. Ctrl-C ends the program at once, during an install or a grouping too, and nothing it was doing is saved. Search, `pool people` and the listings read the stored faces and groups and never start it, and neither does the background service, which never reads faces. When the program is missing, exits, prints something that is not the protocol or does not answer in time, the pass stops with `people.connector_missing`, `people.connector_failed` or `people.connector_timed_out`, keeps the faces read so far, and quotes the last line the program wrote on stderr. A grouping that fails leaves the groups as they were. Until a pass has read as many photos with the new launch, the groups made from the old vectors stay as they are, with their numbers: a program only ever groups the vectors it made, and no other grouping would make the same groups. A program that groups nothing itself is grouped by pool, which gates its faces by size, turn and `confidence` but not by `quality`, since that is on the program's own scale or left out.

`pool-faces-desertant` loads the model once per run. When it does, the library asks Desert Ant Labs (`events.desertant.com`) for a licence unless one it stored earlier still covers the model. The request carries an install id the library makes, the app's id, the platform and the model's and the SDK's versions; never a photo, a face or a faceprint.

### The protocol, `pool-faces/1`

One JSON object per line, both ways; stdout carries only protocol lines and stderr is the program's own. A request is `{"id": 7, "method": "read", ...}`; the answer is `{"id": 7, "result": {...}}` or `{"id": 7, "error": {"message": "..."}}`, in any order. An `install` may send `{"id": 2, "progress": 0.4}` lines before its answer. Fields a side does not know are ignored; any other change is `pool-faces/2`.

| Method | Request | Result |
|---|---|---|
| `hello`, always first | `protocol`, `directory`: the one folder the program keeps its files in (pool makes it, mode 0700) | `protocol`, `name`, `summary`, `license`, `licenseURL`, `revision` (a new one reads every photo again), `grouper` (the grouping's signature; left out when pool should group), `installed`, `concurrency` (reads at once, 1 to 16) |
| `read` | `image`: a PNG pool wrote, upright, sRGB, 1200 px on the short side, removed once answered | `faces`: each a `box` (share of the picture, origin top left), `confidence`, and optionally `quality`, `roll`, `yaw`, `pitch`, `sharpness`, `eyeOpenness` and `vector` |
| `group` | `faces`: `id`, `photo` (a row number that tells faces of one photo apart), `confidence`, `quality`, `vector`; `said`: what you said, every name replaced by a token (`l1`, `l2`) | `groups`: lists of face ids |
| `install`, `remove` | nothing | nothing |

`pool` waits 15 s for `hello`, 2 minutes for a `read`, 30 minutes for a `group`, a minute for `remove`, and 2 minutes between an `install`'s progress lines. A `read` answered with an error leaves that photo for the next run.

## Grouping

Grouping is exact and repeatable: the same faces give the same groups whatever order they come in.

1. Two faces are neighbours when their vectors are at least 0.84 alike (cosine similarity, for macOS's vector; each model has its own scale).
2. A face with at least 3 neighbours, and at least a fifth as many as its best-connected neighbour, is a core face. Core faces that are neighbours form a group.
3. A face with too few neighbours joins a group only when every core face near it is in that one group.
4. A group whose faces spread too far from its centre is grouped again 5% more strictly, up to 6 times.
5. A group that holds faces of two people you told apart is divided between them.
6. Groups whose centres are nearly the same merge, never across two named people or a pair you called different.
7. A face that did not pass the gate joins the group whose centre it is at least 0.80 close to, when the next group is at least 0.03 further, and never a group of someone else than it was named for.

A group keeps its number from run to run: a new group takes the number of the old group most of whose faces it holds. A face in no group has too few look-alikes to be anyone yet. [Benchmarks](benchmarks.md#people) has the scores this was tuned to.

## What you said is kept apart

Faces, vectors and groups are made from the photos and can be made again; they live in the index. Names, merges, removals and ignores are what you said; they live in `people.json` in pool's data folder (`~/Library/Application Support/Pool`, or `POOL_DATA`), readable by you alone and written whole or not at all.

The file holds the people you named and your decisions in order. A decision points at faces by anchor (the photo's id and the face's box), never by group number or row. So names survive a rebuilt index, a new face model and a new grouping: the face at that place in that photo is found again. A decision about a group keeps up to 24 of the group's best faces as anchors; the group that holds them is that person.

Nothing derived is stored: who is in which photo is worked out each time from the groups, your decisions, and the names in Photos. Your word on a face always wins. `pool people undo` appends an undo; no decision is ever deleted.

Each save names the revision it replaces, and a command checks and saves against the same reading: when another writer saved first, the command looks again before it writes, so two writers can never lose a decision or both name one group. A file that contradicts itself (an id used twice, merges in a circle) is refused with `people.store_unreadable` and left as it is.

When you take a merge back, the two people's faces may still be stored as one group. Such a group names nobody until `pool index --people` groups the faces again.

## Names from Photos

People already named in Photos come in as suggestions. Photos keeps each named face's place in its photo, so `pool index --people` matches those faces to its own. A group takes a Photos name when at least three of its faces carry it and at least half of the faces that carry any name agree; two names with equal support give none. `pool people groups` marks such a group `suggested`.

A decision of yours beats the suggestion: name the group something else, ignore it, say it is different from that person, remove a face or a photo, or merge the person into another. Faces you removed from someone no longer count towards their name for the group. When two people in Photos share a name, the commands take the id `pool people` lists. A name taken off someone in Photos leaves `pool` with the next `pool index`. Naming a group with the name Photos suggests for it needs no `--merge`. Reading Photos' names needs Full Disk Access for `pool`; finding and grouping faces does not.

## Best faces

A sheet shows a group's best faces first: eyes open where that can be told, facing the camera, large, sharp, and with a high capture quality. It never uses a score of how good the photo looks. A group's last face on a sheet, marked `?`, is the one least like the rest: when it is someone else, the group is mixed.
