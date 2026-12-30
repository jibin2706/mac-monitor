# MacMonitor

A tiny macOS menu bar monitor: CPU and RAM at a glance, and a process list
you can actually read. Built because Activity Monitor answers "what's slow?"
with too many clicks.

<img src="docs/menubar.png" alt="Menu bar" width="110">

The menu bar shows live CPU % and RAM used % (RAM = app + wired + compressed
memory, Activity Monitor's definition). Click it for the details:

<img src="docs/popover.png" alt="Popover" width="390">

## Features

- **CPU gauge** — total, with user/system split
- **Memory gauge** — used (GB and %), available, and a breakdown line:
  app · wired · compressed · free
- **Health line** — the signals raw percentages miss: memory pressure (the
  kernel's own verdict), swap used and swap in/out rate, thermal state, and
  whole-machine disk read/write throughput. Quiet when fine, coloured when not
- **Slowdown log** — when CPU (≥ 80%), memory pressure, swapping (≥ 2 MB/s)
  or thermal state stays bad for more than 10 seconds, one line is appended
  to `~/Library/Logs/MacMonitor/incidents.jsonl`: when, how long, what
  tripped, the peaks, and the apps responsible. `MacMonitor --incidents`
  prints it in plain English. The file is capped at 1 MB
- **Process list, grouped by app** — all of Chrome's helpers roll up into
  one row with total CPU/memory and a count badge; click to expand the
  members. Apps go by their real names ("Visual Studio Code", not "Code"),
  and anything you ran from a shell gets its own row — "node (via Terminal)"
  — instead of vanishing into the terminal's total. Uncheck *Group* for a
  flat per-process view
- **Sort by CPU or Memory, filter by name**
- **Kill from the list** — right-click a row: Quit (SIGTERM) or Force Kill
  (SIGKILL); on a group row it targets the whole app
- **Real app icons** on every row, resolved from the process's .app bundle
- **Lean** — ~0.2% CPU and ~16 MB RAM while idle; the expensive per-process
  sampling only runs while the popover is open. Refreshes every 5 s

## Reading the numbers

- CPU % is percent of **total machine capacity** (100% = every core busy),
  so per-process figures sum to the header gauge — unlike `top`/Activity
  Monitor, where 100% means one core
- Per-process memory is physical footprint, matching Activity Monitor's
  Memory column
- Grouping uses the same "responsible process" relationship Activity Monitor
  uses (`responsibility_get_pid_responsible_for_pid`). Within an app, a
  process descended from a shell (zsh, bash, fish, …) is split out under the
  command that was typed, so a dev server started in VS Code's terminal is
  "node (via Visual Studio Code)" while VS Code's own language servers stay
  with VS Code
- Processes owned by other users (root daemons) are listed by name with
  blank stats — reading their counters needs privileges an unsandboxed user
  app doesn't have; killing them fails silently for the same reason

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

prints one 2-second sample (CPU, memory breakdown, top processes and app
groups) to the terminal for comparison against `top` / `vm_stat`.

```sh
swift run MacMonitor --snapshot popover.png
```

renders the popover offscreen to a PNG, with no Screen Recording permission
needed.

No dependencies; talks straight to the Mach host APIs (`host_statistics64`,
`host_statistics`), libproc (`proc_pid_rusage`, `proc_pidinfo`), `sysctl`
(memory pressure, swap) and IOKit (disk counters).
