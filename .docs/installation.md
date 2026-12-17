# Installation

This page sets up `pool` on a Mac and connects a coding agent to it. It is written so an agent can follow it too: paste this into yours.

```text
Set up pool on this Mac following https://pool.day/cli/install.md
```

`pool` needs a Mac with Apple silicon on macOS 26 or later.

## For the agent: what needs the person

Some steps can only be done by the person at the Mac, or change what runs on it. Ask before each of them, say what it does, and wait for their yes:

- **The Photos prompt.** `pool permissions request` shows the macOS prompt; only the person can answer it. Ask them to run it, or ask before you run it and tell them to look at the screen.
- **Full Disk Access.** Turned on in System Settings, by the person.
- **The background service.** `pool service install` starts an indexer that runs from every login.
- **Uninstalling.** `pool uninstall --yes` removes the index and the names the person gave people.

Everything else on this page you can run yourself. A suggestion `pool` prints in `next` with `writes: true` is one of these: ask first.

## Steps

1. **Install `pool`** if `pool --version` fails:

   ```bash
   brew install ram-company/tap/pool
   ```

   Without Homebrew, use [the install script](#the-install-script). If it says its `bin` folder is not on your `PATH`, the line it prints fixes that for new terminals; until then, and in a shell that does not read that file, call `pool` by the full path it printed (`~/.local/bin/pool` by default).

2. **Connect the agent**: do the section below that matches it.

3. **Get Photos access.** Ask the person, then run once:

   ```bash
   pool permissions request
   ```

4. **Check the setup:**

   ```bash
   pool doctor --json
   ```

   It checks Photos access, the model, the index and the background service, and each failed check carries the command that fixes it. If its `photos` check says access is `restricted`, stop here and tell the person: something on this Mac, such as a management profile, blocks Photos access, `pool` cannot read the library, and no command fixes it.

5. **Build the index:**

   ```bash
   pool index
   ```

   The first run downloads the search model, about 376 MB, then reads every photo, newest first, which takes minutes on a large library. It waits for its pass to finish, so run it in its own shell. It is safe to stop and run again. Once the model is downloaded and until the pass finishes, search with `--partial` and say the results are partial.

6. **Keep it current**, if the person agrees: `pool service install` runs the indexer in the background from login and picks up new photos as the library changes.

   The service keeps going when one source cannot be read: Photos access was taken away, a folder was deleted or its drive is not mounted, or a folder became a link to another folder. That pass leaves the source out, keeps its photos in the index as they were, and tries it again at the next pass. Each pass names what it left out under `problems` in its `pool.index/1` document, with the source, an error code, a sentence and a hint; the service writes each pass's document to its log, `~/Library/Logs/Pool/index.log` (past 10 MB it starts again and the one before stays as `index.log.1`), and `pool index --watch` on a terminal prints them as `warning:` and `hint:` lines. `pool index` run once stops with that error instead. Search keeps finding the photos the index already holds.

## Claude Code

The plugin adds the skill. In Claude Code:

```text
/plugin install pool --marketplace ram-company/pool-cli
```

That needs Claude Code 2.1.275 or later; on an older one, run `claude plugin marketplace add ram-company/pool-cli` and `claude plugin install pool@pool`. After pool updates, `claude plugin update pool@pool` brings the skill that matches it.

## Codex, Cursor and other agents

Install the skill for the agents the skills CLI knows (it needs Node.js):

```bash
npx skills add ram-company/pool-cli
```

The skill asks the installed `pool` for its guide, `pool skill`, so the agent always reads the one that matches the installed version. Without the skill, one line in the project's `AGENTS.md` does the same:

```md
Find photos on this Mac with `pool`: run `pool skill` first and follow the guide it prints.
```

## Full Disk Access

`pool permissions request` shows the macOS Photos prompt for Pool CLI once. Pool CLI is the small app `pool` runs inside, so that macOS can show its name and icon.

Reading the people the person named in Photos, and faster indexing, also need Full Disk Access for Pool CLI. `pool doctor` says when either is missing and what to run: `pool permissions request` the first time, or the command that opens the right list in System Settings once macOS has an answer on record, with the path to add for Full Disk Access. On a Mac whose management profile blocks Photos access it says so and has no command to offer.

## The install script

```bash
curl -fsSL https://pool.day/cli/install | bash
```

- `pool.day/cli/install` redirects to the latest release's own `install.sh`. The script is a file of each release, so what you run is the installer that release was tested with.
- It installs into `~/.local` without sudo: the program in `~/.local/share/pool` and the link `~/.local/bin/pool`. `POOL_INSTALL_PREFIX` picks another place, and `POOL_VERSION` another release than the latest: `curl -fsSL https://github.com/ram-company/pool-cli/releases/download/v0.1.3/install.sh | POOL_VERSION=0.1.3 bash`.
- It installs nothing unless the download matches its checksum and is signed by Random Access Memories Co. Every release is notarized by Apple.
- When the folder with the link is not on your `PATH`, it prints the line to add.
- Run again, it replaces the program, and restarts the background indexer when the indexer runs that copy.

To build from source, follow [Build and install](../AGENTS.md#build-and-install).

## Uninstall

```bash
pool uninstall          # lists what would go and changes nothing
pool uninstall --yes    # removes the index, models, names, settings, keys, logs and the background service
```

It removes only what pool wrote: other files in its folders stay. With Homebrew, an upgrade or `brew uninstall pool` keeps your index and the names you gave people; run `pool uninstall --yes` before `brew uninstall pool` to remove everything. The plugin and the skill are removed with the agent's own commands.
