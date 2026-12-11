# CI Dashboard

A small native Mac menu-bar app that shows self-hosted GitHub Actions CI at a glance, for any number of repos:

- **Running now:** each job, its repo, workflow and branch, the runner it's on, how long it has run, and its current step.
- **Queued:** each waiting job, how long it has waited, and which runner labels it needs.
- **Macs:** one card per CI Mac with CPU (and load per core), memory used and % free, free SSD against that Mac's CI
  disk floor, thermal state and die temperature (average and peak), 15-minute CPU and temperature sparklines, and the
  Mac's own runners (state, labels, current job, how fresh its log is). Runners no Mac claims show under
  **Other runners**, so none disappear.
- **Runners** are each online, offline, busy, idle, or **holding** (online but not taking jobs after a failed
  cleanup, when you give it the runner's log).
- **Recent runs:** the last 10 completed runs across your repos, with conclusion, duration and when they finished.

The **menu-bar icon** is a status dot plus the number of jobs running. The dot is green (idle), blue (running),
orange (needs a look: a job queued over 3 minutes, a fetch error, a Mac under its disk floor, a Mac thermally
*Serious* or a die at 85 °C or more, or a Mac unreachable over SSH) or red (a runner holding, a job queued over
10 minutes, jobs queued for a lane with no runner online, or a Mac thermally *Critical* or a die at 95 °C or more).
Click it for the **popover**: the fleet banner, one line per Mac with any warning, then what's running and queued
(click a job to open it). Its footer opens the window (⌘O), refreshes (⌘R) or opens Settings.

**It only reads.** It never cancels, re-runs or dispatches workflows, and never changes runners, repo settings or the
Macs. Every GitHub call is `gh api <path>` (a GET); log reading is a local file or `ssh <host> tail`.

### How Mac health is read
- **This Mac** (a Mac with an empty SSH target): natively, with no other program: Mach CPU and memory counters, the
  load average, `statfs` for the boot volume, `ProcessInfo` thermal state, and die temperatures from the IOHID sensors.
- **Other Macs:** one fixed, read-only command per Mac over
  `ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=yes …` (no password prompts, never
  trusts an unknown host key, no forwarding). `-F /dev/null` means ssh reads no config file, so nothing in
  `~/.ssh/config` (a `Match exec` hook, for example) ever executes on a poll. It also means aliases, users and keys
  set there do not apply: enter each Mac's SSH target as `user@host`, or an IP address or hostname, directly, and
  use a key that is a default identity file (such as `~/.ssh/id_ed25519`) or already in your ssh agent. It runs `sysctl`, `vm_stat`, `df -k /`, `notifyutil` (thermal pressure) and, only
  if Apple's developer tools are already installed, a short `python3 -I -B -S` snippet (isolated: no user site-packages, no `.pyc` files) that reads CPU ticks and die
  sensors.
  No sudo, nothing installed. A Mac without developer tools still reports everything but CPU % and die temperature.
- All Macs are read at once with a 9-second limit each (ssh itself gets 4 s), every 30 seconds (every 10 while the window is open). The SSH
  target is checked before use (letters, digits, `.`, `_`, `-`, `@`, `:`; never starting with `-`).

## Requirements
- macOS 15 or later, Xcode 16 or later, [xcodegen](https://github.com/yonaskolb/XcodeGen). Built with Xcode 26
  (Swift 6.2) and run on macOS 26, the popover's buttons use Liquid Glass; otherwise they fall back to bordered buttons.
- The [GitHub CLI](https://cli.github.com), signed in (`gh auth status`) with access to the repos' Actions runners
  (repo admin). The app uses your `gh` login and stores no token.

## Build and install
```bash
xcodegen generate
xcodebuild build -project CIDashboard.xcodeproj -scheme CIDashboard -configuration Release -derivedDataPath build/dd
cp -R "build/dd/Build/Products/Release/CI Dashboard.app" ~/Applications/
open ~/Applications/"CI Dashboard.app"
```
Tests: `xcodebuild test -project CIDashboard.xcodeproj -scheme CIDashboard -destination 'platform=macOS'`.
Two opt-in extras: `TEST_RUNNER_SNAPSHOT_DIR=/tmp` renders the popover and window, Light and Dark, with sample data
to `/tmp/ci-dashboard-preview-*.png`; `TEST_RUNNER_LIVE_TELEMETRY=1` with
`-only-testing:CIDashboardTests/FleetTests/testLiveFleetProbe` reads the real Macs and prints what it found.

## Setup
Click the menu-bar dot, then the gear:
- **Repos:** add `owner/repo`, or press **Find repos** to list repos you own that have self-hosted runners.
  *Check hourly* repeats the search. It only suggests; you add.
- **Runner logs (optional):** per runner, a log file on this Mac or a host and path read with
  `ssh -F /dev/null <host> tail` (non-interactive, default port 22; `~/.ssh/config` aliases, users, ports,
  `ProxyCommand`, and `IdentityFile` entries are not read — enter `user@host`, hostname or IP directly, with a default
  identity key or ssh-agent key and an already-trusted host key such as `~/.ssh/known_hosts`). Two patterns decide
  *holding*: the runner is holding when the latest
  line matching either pattern matches **Holding when**.
- **Macs:** each Mac's name, role, SSH target (`user@host`, or an IP address or hostname, entered directly:
  `~/.ssh/config` aliases are not read; leave empty for this Mac), runner name prefixes (a runner belongs to the Mac
  with the longest matching prefix, ignoring case) and CI disk floor in GB.
  Defaults: M5 Ultra (`10.10.10.2`, `studio-ultra-`, 150 GB), M5 Max (this Mac, `studio-max-`/`studio-`, 120 GB) and
  Mac Mini (`ches-mac-mini.local`, `mini-`, 30 GB). **Restore defaults** brings them back.
- **General:** launch at login; notify when something goes red (on by default); refresh every 15, 30 (default) or
  60 seconds; the path to `gh` if it isn't found automatically.
- **A runner you parked on purpose:** right-click its row and mark it disabled, so it shows grey *Disabled* instead
  of orange *Offline*.

Settings stay in this Mac's preferences (`io.github.che1195.CIDashboard`), never in the repo.

Launch options: `--open-window` opens the dashboard window at launch; `--snapshot-to <file.png>` saves a picture of
that window after the first refresh (the app capturing its own window, so no screen-recording permission needed).

See [docs/spec.md](docs/spec.md) for the full rules.
