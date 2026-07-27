# MacMonitor

A minimal macOS menu bar monitor: CPU usage and available RAM at a glance,
with a process list that works both ways — **grouped by app** (Chrome's 40+
helpers roll up into one row so you can see what's really eating resources)
or **flat per-process** via the Group checkbox. Grouped rows expand to show
their member processes.

The menu bar shows `CPU 12% · RAM 68%` (RAM % is used memory: app + wired +
compressed). Click it for:

- CPU gauge (total / user / system)
- Memory gauge using Activity Monitor's definition of "used"
  (app memory + wired + compressed), so *available* matches what you'd expect
- Process list sortable by CPU or Memory, with a filter box
  - Grouping uses the same "responsible process" relationship Activity
    Monitor uses (via `responsibility_get_pid_responsible_for_pid`)
- Kill processes: hover a row and click the red ✕ (SIGTERM), or right-click
  for Quit / Force Kill (SIGKILL); on a group row this targets the whole app.
  Killing other users' processes fails silently (needs privileges)
  - CPU % is percent of total machine capacity over the 5s sample window
    (100% = every core busy), so per-process figures sum to the header gauge —
    unlike `top`/Activity Monitor, where 100% means one core
  - Memory is physical footprint (same as Activity Monitor's Memory column)
  - Processes owned by other users (root daemons) appear by name with blank
    stats — reading their counters needs privileges an unsandboxed user app
    doesn't have

## Build & run

```sh
swift run                # run directly (menu bar item appears)
./make-app.sh            # build dist/MacMonitor.app
./make-app.sh --install  # ...and copy it to /Applications
```

To launch at login: System Settings → General → Login Items → add MacMonitor.

## Sanity-check the numbers

```sh
swift run MacMonitor --sample
```

prints one 2-second sample (CPU, memory breakdown, top 15 processes) to the
terminal for comparison against `top`.

No dependencies; talks straight to the Mach host APIs (`host_statistics64`,
`host_statistics`) and libproc (`proc_pid_rusage`, `proc_pidinfo`).
