# Caretaker

Find out which process keeps writing to disk on your Mac.

A build finishes, you close the terminal, and a background job keeps writing.
Caretaker watches for sustained writes and alerts you with the process name.
You can look back at the incident even after the process exits.

Caretaker also warns you when your disk is filling up. It runs independently
of your apps and coding agents. You decide what to stop or delete.

In this simulation, two jobs each write 600 MB in ten minutes. One finishes
in a single burst. Only the steady writer triggers an incident. Run the
test from the checkout to reproduce this excerpt.

```console
$ swift test --filter incidentExampleForDocumentation
...
incidents: 1 of at most 100 retained ...
  ...
  process: log-writer (PID 42, start 1700000000.000007)
  ...
  opening disk_io_writes: average 976.6 KiB/s (1000000 B/s) over 600.0 s ...
```

## Install

On macOS 14 or later with Git and Swift 6, build the app locally.

```sh
git clone https://github.com/dungle-scrubs/caretaker-macos.git
cd caretaker-macos
sh scripts/install.sh
app="$HOME/Applications/Caretaker-macOS.app"
caretaker="$app/Contents/MacOS/caretaker"
"$caretaker" version
```

The script signs the bundle locally and refuses to overwrite an existing
copy. It leaves the monitor stopped. In a new terminal, repeat the two
variable assignments above.

## Usage

### Enable Mac alerts

Open the bundle once to request permission. Allow notifications when macOS
asks, then send a test alert.

```sh
open -n -g -W "$app" --args notifications authorize
"$caretaker" notifications test
```

### Watch for sustained writes

Leave this running in a terminal. The monitor stays quiet while it records
incidents. Press Control-C to stop it.

```sh
"$caretaker" monitor
```

### Check what happened

During monitoring or after it stops, look up the process name, time window
and write rate for each incident.

```sh
"$HOME/Applications/Caretaker-macOS.app/Contents/MacOS/caretaker" incidents
```

### Check whether alerts are ready

Run this in another terminal. A zero exit code means the monitor is live,
its heartbeat is fresh and it can warn you.

```sh
"$HOME/Applications/Caretaker-macOS.app/Contents/MacOS/caretaker" status --json
```

## Reference

- **Writes.** Every ten seconds, Caretaker samples processes running as your
  user. By default, a process must average at least 250,000 bytes per second
  over ten measured minutes and write during at least half that time.
  Caretaker checks disk I/O and logical writes separately. Neither tells
  you how much a file grew or whether the process is safe to stop.
- **Disk space.** Warnings start at 85% used on your home volume and repeat
  every six hours until usage falls below 83%.
- **GitHub Actions.** If you have runner registrations under
  `~/.local/share/actions-runners/*/.runner`, Caretaker uses the GitHub CLI
  to check repository visibility hourly and warns about public repositories.
- **Local data.** The monitor keeps up to 100 incidents under
  `~/.local/state/caretaker-macos`. These include process names and IDs.
  It discards raw samples. Check incident output before sharing it.
- **Paths.** Optional settings go in `~/.config/caretaker-macos/config.json`.
  Caretaker respects XDG config and state locations. Absolute
  `FLEET_CONFIG_DIR` and `FLEET_STATE_DIR` overrides take precedence.
  Leave these unset to keep the default directories separate.

Run `"$caretaker" --help` for sampling options and path overrides.
See [Policy.swift](Sources/CaretakerCore/Policy.swift) for configuration defaults.

## Contributing

Run `swift test` from the checkout. Use simulated processes and timestamps
for new examples, as in [the example test](Tests/CaretakerCoreTests/ExampleTests.swift).

## License

[MIT](LICENSE)
