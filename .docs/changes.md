# Changing the library

`pool` changes the Photos library only through the commands on this page. Each takes photo ids, as a search prints them with `--format ids`, given on the line or piped in with `-` (one id a line); none takes a query or a filter, so what changes is exactly what you listed.

```bash
pool search --album=Lisbon --limit 500 --format ids     # look at what this finds first
pool search --album=Lisbon --limit 500 --format ids | pool favorite -
pool albums create "Lisbon, the good ones" <ids…>
```

| Command | What it does | Taken back by |
|---|---|---|
| `pool delete <ids…>` | Moves photos to Photos' Recently Deleted | You, in Photos, for about 30 days |
| `pool hide <ids…>` | Moves photos to Photos' Hidden album | You, in Photos |
| `pool favorite <ids…>`, `pool unfavorite <ids…>` | Sets or clears the favourite | The other command |
| `pool albums create <title> [ids…]` | Makes an album, with photos or empty | `pool albums delete` |
| `pool albums rename <album> <title>` | Renames an album | Renaming it back |
| `pool albums add <album> <ids…>` | Puts photos into an album | `pool albums remove` |
| `pool albums remove <album> <ids…>` | Takes photos out of an album; they stay in the library | `pool albums add` |
| `pool albums move <from> <to> <ids…>` | Out of one album and into another, in one step | `pool albums add` and `remove` |
| `pool albums delete <album>` | Deletes the album, never its photos | `pool albums create`: a new album, new id |

An album is named by its title or its id (`pool albums` lists both). When two albums share a title the command stops with `change.ambiguous_album` and their ids. A title is checked against Photos itself before anything changes: if the album was renamed there since the last `pool index`, or another album took the title, the command is `change.refused`. An id always means that album. Only an album of your own can be changed: a shared album, a smart album and a folder's subfolder are `change.refused`.

## What pool cannot take back

`pool delete`, `pool hide` and `pool albums delete` only say what they would do. `--yes` is your agreement, and macOS then asks you once more at the Mac; `pool` cannot answer that for you.

```bash
pool delete <ids…>            # "Would delete 12 photos (2 of them favourites). Nothing was changed. …"
pool delete <ids…> --yes      # macOS asks; then they are in Recently Deleted
```

- With iCloud Photos, a deleted or hidden photo changes on every device.
- Nothing in `pool` restores a deleted photo. Photos does, from Recently Deleted.
- Nothing in `pool` shows a hidden photo again. Once a photo is hidden, Photos stops showing it to `pool` at all, so it leaves the index and no command can name it. You show it again in Photos' Hidden album.
- A deleted album comes back with `pool albums create` as a new album with a new id, holding the photos it held that Photos still shows `pool`: one hidden since is reported as `missing`.

## When macOS asks

macOS asks you at the Mac before a delete or a hide. `pool` waits 90 seconds for your answer (`--wait <seconds>` for longer). "Don't Allow" is `change.declined` and changes nothing.

A change that is not finished in that time is `change.unanswered`. Most likely the question is still on the screen, and it stays there: if you agree to it later, the change is still made, although the command has ended. So do not run the command again, which would ask a second time. What happened shows once `pool index` has read the library again; `pool show` and `pool albums` read the index, which a command that gave up leaves as it was.

While such a question is unanswered, `pool` asks about no other delete or hide: the command is `change.pending`. That holds from the moment `pool` asks, so also while another command is still waiting, and after a Ctrl-C. It runs once the index shows that the earlier change went through. If you said no, or no question is on the screen, add `--ask-again`.

## What a change prints

Piped, every command on this page prints one `pool.change/1` document:

```json
{"schema": "pool.change/1", "success": true, "data": {
  "change": "album.add", "applied": true, "photos": 3,
  "changed": 2, "unchanged": 1, "missing": [], "refused": [],
  "album": {"id": "…", "title": "Lisbon, the good ones"},
  "undo": ["pool albums remove … … …"],
  "message": "Added 2 photos to \"Lisbon, the good ones\". 1 photo needed no change."}}
```

- `photos` is how many ids you gave. `changed` is how many the change took effect on, and `unchanged` how many were already so.
- `missing` lists ids the library no longer has, and `refused` ids it only shows and will not change. Neither stops the rest.
- `undo` is the commands that take the change back, for exactly the photos it changed; it is empty for a delete and a hide. It never carries `--yes`: the one that deletes an album you made previews like any delete.
- `--dry-run` prints the same document with `applied` false and changes nothing.

`pool changes` lists what `pool` changed, newest first, 20 at a time (`--limit`, `--offset`), each with its `undo`, so a lost output is not a lost way back. It is a record: nothing replays it. It also shows a change macOS asked about that nobody answered, as `unanswered`; for an album's delete that line carries the command that makes the album again, in case you agreed after `pool` stopped waiting. The record is `changes.jsonl` in pool's data folder, readable by you alone.

After a change the index already agrees with it: a search does not return a deleted or hidden photo, and `--album` sees the new membership.

## What is not here

- A folder source is only read: every change to its files is `change.unsupported`. One command changes the photos of one source.
- Captions, keywords, ratings, dates and locations are not changed.
- Shared albums and folders of albums are not changed.
