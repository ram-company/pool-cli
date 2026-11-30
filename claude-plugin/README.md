# Pool CLI plugin for Claude

Search the photo library on your Mac by what photos show, when and where they were taken, through the `pool` command-line tool.

The plugin carries one skill, `pool`, which teaches Claude to use `pool` and to read the guide the installed tool prints (`pool skill`). It needs `pool` installed on a Mac with Apple silicon on macOS 26 or later: see https://pool.day/cli.

Photos are indexed and searched on the Mac. Nothing is uploaded without your agreement.

## Install in Claude Code

```text
/plugin install pool --marketplace ram-company/pool-cli
```

That one step needs Claude Code 2.1.275 or later. On earlier versions, add the marketplace first:

```text
/plugin marketplace add ram-company/pool-cli
/plugin install pool@pool
```

## What it runs

The plugin has no hooks, servers or scripts. The skill asks Claude to run the `pool` installed on your Mac, and to ask you before any command that changes your library, starts a background service, accepts a model licence or uploads photos. `pool` itself downloads its search model on the first `pool index`, place data and other models only when asked, and sends anonymous usage counts that `pool telemetry disable` turns off: see https://github.com/ram-company/pool-cli/blob/main/.docs/telemetry.md.

Source: https://github.com/ram-company/pool-cli. Licence: Apache 2.0.
