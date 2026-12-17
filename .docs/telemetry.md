# Telemetry

`pool` records anonymous usage counts, so we can see which commands are used and where they fail. It is on by default and one command turns it off. The SDK, PoolKit, sends nothing.

The first command that records an event prints this once on stderr, as it ends and before the event is kept:

```text
pool records anonymous usage counts: the command, its options by name and how it ended, never a search text, a path or a name. `pool telemetry` shows what is sent; `pool telemetry disable` or DO_NOT_TRACK=1 turns it off. This notice is shown once.
```

It never goes to stdout or into a JSON document, and it is not printed where nothing is recorded (telemetry turned off, `DO_NOT_TRACK`, a CI run, a build that was not installed). After `pool telemetry disable` and `enable`, it is shown again. The install script and the Homebrew cask's caveats say the same at install time.

```bash
pool telemetry            # on or off, and exactly what is waiting to be sent
pool telemetry disable    # off, and forgets the install id and what was waiting
pool telemetry enable
```

## Turning it off

Any one of these is enough:

- `pool telemetry disable`, which is kept as `telemetry.enabled` in the settings file.
- `DO_NOT_TRACK=1` in the environment, the convention many tools share.
- `POOL_TELEMETRY=0` in the environment.

Nothing is recorded in a CI run (`CI` is set) or by a build that was not installed, such as one run from its build folder.

## What is sent

One event per command, when the command ends:

| Field | Example | What it is |
|---|---|---|
| `command` | `albums add` | The command by its words. A word that is no command is recorded as `unknown`, never as typed |
| `options` | `["--limit", "--person"]` | The options used, by name. Never a value |
| `outcome` | `ok`, `access.denied` | `ok`, or the stable code of the error |
| `exitCode` | `0` | The exit code |
| `milliseconds` | `41` | How long the command ran, at most a day (86,400,000) |
| `interactive` | `false` | Whether the output went to a terminal |
| `version` | `1.0.0` | pool's version |
| `system` | `27.2` | The macOS version |
| `architecture` | `arm64` | The Mac's processor type |
| `id`, `time` | | A random id for the event and when it happened, so one sent twice is counted once |

With them goes an install id: a random identifier made on this Mac the first time an event is recorded. It is not derived from the Mac, an account or anything in a library, and `pool telemetry disable` deletes it.

## What is never sent

Search text, arguments, option values, file paths, photo ids, album titles, people's names, counts of anything in a library, error messages, provider keys, and the names of other tools on the Mac. The code that builds an event is handed none of these.

## Seeing it for yourself

- `pool telemetry` prints what is waiting, as it will be sent.
- `POOL_TELEMETRY_DEBUG=1 pool <command>` prints the command's event on stderr and records nothing, also when telemetry is off.
- The event is built in `Sources/pool/TelemetryCommand.swift` and kept and sent by `Sources/PoolCLICore/Telemetry.swift`.

## Where it goes

Events wait in `telemetry.json` in pool's data folder, a file only you can read. A command never waits for the network: when a send is due, at most once a minute, pool starts it as a separate process and ends.

They are sent to `https://telemetry.pool.day/v1/events`, a collector we run. It accepts only the fields above and refuses anything else, does not keep or pass on the IP address a request came from, and forwards the events to Mixpanel, the analytics service we use. `POOL_TELEMETRY_URL` sends them to another collector.

`pool uninstall` removes the file.
