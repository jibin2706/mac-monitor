# MacMonitor

A tiny macOS menu bar monitor: CPU and RAM at a glance, and a process list
you can actually read. Built because Activity Monitor answers "what's slow?"
with too many clicks.

<img src="docs/menubar.png" alt="Menu bar: gauge" width="31"> <img src="docs/menubar-icons.png" alt="Menu bar: icons and numbers" width="103"> <img src="docs/menubar-letters.png" alt="Menu bar: letters and numbers" width="66">

By default the menu bar item is a single gauge whose needle follows CPU; it
turns into numbers only when something needs attention (CPU ≥ 70%, memory
pressure, heavy swapping, a hot machine or a runaway process). The gear menu
in the popover switches it to always show live CPU % and RAM used %, with
icons or as `C24 M71` (RAM = app + wired + compressed memory, Activity
Monitor's definition). Click it for the details:

<img src="docs/popover.png" alt="Popover" width="390">

## Features

- **CPU tile** — total, with user/system split and a sparkline of the last
  ten minutes
- **Memory tile** — % used, a bar split into app · wired · compressed, and
  how much is available (hover for what is truly free)
- **Health line** — the signals raw percentages miss: memory pressure (the
  kernel's own verdict), swap used and swap in/out rate, thermal state, and
  whole-machine disk read/write throughput. Quiet when fine, coloured when not
- **Last 10 min** — a scrubbable CPU chart of the past ten minutes with the
  slow stretches shaded. Hover any moment to see its health signals and the
  heaviest apps at that time, so a spike that already ended can still be
  explained. Kept in memory only (120 samples)
- **Slowdown log** — when CPU (≥ 80%), memory pressure, swapping (≥ 2 MB/s)
  or thermal state stays bad for more than 10 seconds, one line is appended
  to `~/Library/Logs/MacMonitor/incidents.jsonl`: when, how long, what
  tripped, the peaks, and the apps responsible. `MacMonitor --incidents`
  prints it in plain English, and the *Slowdowns* tab lists the latest 20.
  A slowdown that drags on is written in 5-minute chunks, so little is lost
  if the app quits midway, and shown as one. The file is capped at 1 MB
- **Runaway processes** — one process that keeps about a whole core busy
  for ten minutes straight is logged the same way, and named in the
  popover's footer for as long as it carries on. On an eight-core Mac that
  is only 12% CPU, far below every other threshold here, but it is what
  drains a battery and spins up the fans
- **Process list, grouped by app** — all of Chrome's helpers roll up into
  one row with total CPU/memory and a count badge; click to expand the
  members. Apps go by their real names ("Visual Studio Code", not "Code"),
  and anything you ran from a shell gets its own row, named for the folder
  it was run in — "node in my-api (via Terminal)" — instead of vanishing
  into the terminal's total, so two dev servers in two projects are two
  rows. Uncheck *Group* for a flat per-process view
- **Sort by CPU or Memory, filter by name**
- **Kill from the list** — hover a row and click its **…** button, or
  right-click it: Quit or Force Kill (SIGKILL); on a group row it targets
  the whole app. Quit asks an app the way ⌘Q does, so it can still offer to
  save what is open; anything without a Dock icon gets SIGTERM
- **Copy PID, Reveal in Finder** — in the same menu: the pid ready to paste
  after `kill` or `lldb -p`, and the app or the executable a row stands
  for, selected in Finder
- **Real app icons** on every row, resolved from the process's .app bundle
- **Lean** — barely registers in Activity Monitor while idle. Refreshes
  every 5 s; the per-process pass runs on alternate ticks while the machine
  is calm and every tick once something looks elevated, the popover is
  only updated while it is open, and the menu bar item is not redrawn
  while the screen is locked or the display is asleep

## Install

Download `MacMonitor-<version>.dmg` from the
[latest release](https://github.com/jibin2706/mac-monitor/releases/latest),
open it and drag MacMonitor into Applications. It needs macOS 14 or later
and runs on both Apple silicon and Intel.

MacMonitor is not notarized by Apple, which takes a paid developer account,
so macOS won't open it the first time without being told to:

1. Open MacMonitor from Applications. macOS says it could not verify the
   app; click **Done**.
2. Open System Settings → Privacy & Security and scroll down to *Security*.
   Next to the note that MacMonitor was blocked, click **Open Anyway**.
3. Click **Open Anyway** again and enter your password or use Touch ID.

On macOS 14, Control-clicking the app and choosing **Open** does the same in
one step. So does this, from a terminal:

```sh
xattr -dr com.apple.quarantine /Applications/MacMonitor.app
```

It is needed once for each version you download. MacMonitor then lives in
the menu bar only: look for the gauge there, not for an icon in the Dock.

## Reading the numbers

- CPU % is percent of **total machine capacity** (100% = every core busy),
  so per-process figures sum to the header gauge — unlike `top`/Activity
  Monitor, where 100% means one core
- Per-process memory is physical footprint, matching Activity Monitor's
  Memory column
- Grouping uses the same "responsible process" relationship Activity Monitor
  uses (`responsibility_get_pid_responsible_for_pid`). Within an app, a
  process descended from a shell (zsh, bash, fish, …) is split out under the
  command that was typed and the folder it was typed in, so a dev server
  started in VS Code's terminal is "node in my-api (via Visual Studio Code)"
  while VS Code's own language servers stay with VS Code. The same command
  run twice in one folder is one row; one typed in the home folder is named
  without a folder. A tool run through Volta goes by the name that was
  typed (`node`, `pnpm`), not by the shim Volta starts in its place
- Processes owned by other users (root daemons) are listed by name with a
  dash in place of stats — reading their counters needs privileges an
  unsandboxed user app doesn't have; macOS refuses to stop them for the same
  reason, and the popover says so. Their combined load shows up as "Kernel
  and root daemons" in the history and the slowdown log: machine CPU minus
  everything that could be read. Once that passes 10%, MacMonitor asks `ps`,
  which is allowed to read them, and they get figures and a place in the
  history and the log like everything else (`mds_stores`, `backupd`,
  `WindowServer`); what is left under "Kernel and root daemons" is then
  mostly the kernel. Their memory is resident size, the nearest `ps` has to
  a footprint. A run of `ps` costs about as much CPU as a whole sample, so
  a calm machine is never asked

## Build & run

An Xcode project (Xcode 16 or later): open `MacMonitor.xcodeproj` and press
⌘R to run or ⌘U to test. From the terminal:

```sh
./make-app.sh            # build dist/MacMonitor.app
./make-app.sh --install  # ...and copy it to /Applications
./make-app.sh --dmg      # ...and pack dist/MacMonitor-<version>.dmg for a release
xcodebuild test -project MacMonitor.xcodeproj -scheme MacMonitor
```

The app is signed to run locally and is not sandboxed: reading other
processes' counters and signalling them is not possible from the sandbox.

GitHub Actions runs the tests on every push to `main` and every pull
request. Pushing a tag `v<version>` also builds the disk image there and
attaches it to a draft release, ready for its notes.

To launch at login, tick *Launch at login* in the popover's gear menu.

## Sanity-check the numbers

```sh
dist/MacMonitor.app/Contents/MacOS/MacMonitor --sample
```

prints one 2-second sample (CPU, memory breakdown, top processes and app
groups, other users' processes included) to the terminal for comparison
against `top` / `vm_stat`.

```sh
dist/MacMonitor.app/Contents/MacOS/MacMonitor --snapshot popover.png
```

renders the popover offscreen to a PNG, with no Screen Recording permission
needed. Add `--pane history` or `--pane slowdowns` for the other tabs,
`--wait 60` to let history accumulate first, and `--appearance dark` or
`light` to not depend on which the system is in at the time.

No dependencies; talks straight to the Mach host APIs (`host_statistics64`,
`host_statistics`), libproc (`proc_pid_rusage`, `proc_pidinfo`), `sysctl`
(memory pressure, swap) and IOKit (disk counters), and runs `ps` for the
processes only root may read.
