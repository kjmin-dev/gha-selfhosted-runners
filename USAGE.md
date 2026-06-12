# USAGE

Detailed guide for `runner.sh`. See [README.md](./README.md) for a quick start.

## Targets

A **target** is what a runner is bound to:

- **Repo** (`owner/repo`) — runner serves jobs from one specific repository
- **Org** (`owner`) — runner serves jobs from any repository under the organization (requires `admin:org` scope on your `gh` token)

`runner.sh` distinguishes them by the presence of `/`.

```sh
./runner.sh add octocat/hello-world   # repo-level
./runner.sh add my-org                # org-level
```

## Command reference

| Command | Args | Effect |
|---|---|---|
| `add` | `<target> [--labels <csv>] [--name <name>] [--group <group>] [--version <ver>]` | Auto-download tarball → extract → `config.sh` → install service → start. Flags override `runner.env` for this `add` (see [Per-runner overrides](#per-runner-overrides)). |
| `start` | `<target> \| --all` | Load service (install service unit if missing). `--all` starts every registered runner. |
| `stop` | `<target> \| --all` | Unload service. Service unit and GitHub registration kept. `--all` stops every registered runner. |
| `restart` | `<target> \| --all` | Stop then start — handy after editing a runner's `.path`/`.env` (see [Customizing the job environment](#customizing-the-job-environment-path-and-env-vars)). |
| `remove` | `<target>` | Stop → uninstall service unit → unregister from GitHub → delete runner directory |
| `status` | `<target>` | Detail for one runner — local service state plus GitHub's view |
| `logs` | `<target> [-f]` | Tail the runner's listener log; `-f` follows |
| `list` | — | All runners managed in this checkout (local view) |
| `help` | — | Usage string |

`list` is a fast, offline-safe **local** view (service state only). `status <target>` additionally queries GitHub and adds a `github:` line, so it can reveal a runner that is locally "running" but offline on GitHub (crash-looping or revoked credentials).

Local state values shown by `list`/`status`:

- `running` — service loaded, runner online
- `stopped (unit installed)` — service unit present but unloaded. `start` resumes.
- `off` — no service unit. `start` will install one, or use `add` for a fresh setup.

The `github:` line in `status` reports GitHub's view of the runner:

- `online (idle)` / `online (busy)` — registered and connected
- `offline` — registered but not currently connected
- `not registered` — no runner with this name found for the target
- `unavailable (gh api failed)` — couldn't query GitHub (missing scopes or network); `status` still succeeds
- `unknown (no registration metadata)` — the runner directory has no parseable `.runner` file

GitHub's status field can lag ~1 minute behind reality.

Re-running `start`, `stop`, or `restart` is safe (idempotent); `add` refuses a
target that already exists, and `remove` refuses one that doesn't.

## Configuration

Copy the template and edit:
```sh
cp runner.env.example runner.env
$EDITOR runner.env
```

| Variable | Default | Notes |
|---|---|---|
| `RUNNER_VERSION` | `latest` | Used for fresh `add`s — `latest` resolves to the newest [actions/runner release](https://github.com/actions/runner/releases) at `add` time. Pin (e.g. `RUNNER_VERSION=2.334.0`) for reproducible adds. Existing runners self-update independently. |
| `RUNNER_NAME` | `hostname -s` | Name shown on GitHub. Must be unique within a target. |
| `RUNNER_LABELS` | (empty) | Extra labels, comma-separated, no spaces. Default labels (`self-hosted`, OS, arch) are always added by GitHub. |
| `RUNNER_GROUP` | (empty) | Org-level only. Sets the runner group during registration. |

Changes to `runner.env` apply to subsequent `add` calls. Existing runners are not retroactively reconfigured.

### Per-runner overrides

To configure two runners differently you don't have to edit `runner.env`
between `add`s — pass overrides as flags on the `add` command. Each flag
overrides the matching `runner.env` value (or default) for that one invocation:

| Flag | Overrides | Notes |
|---|---|---|
| `--labels <csv>` | `RUNNER_LABELS` | Comma-separated, no spaces |
| `--name <name>` | `RUNNER_NAME` | No spaces |
| `--group <group>` | `RUNNER_GROUP` | Org targets only; errors on a repo target |
| `--version <ver>` | `RUNNER_VERSION` | `latest` or a pin like `2.334.0` |

Precedence is **flag > `runner.env` > default**. Only the space-separated
`--flag value` form is accepted (not `--flag=value`).

```sh
./runner.sh add octocat/hello-world --labels gpu --name mac-gpu-1
```

Flags are **not** persisted. They apply only to the `add` that runs them — a
later `remove` + `add` re-registration uses whatever flags (or `runner.env`
values) you pass at that time.

## Scenarios

### Add a runner

```sh
./runner.sh add octocat/hello-world
./runner.sh add my-org
```

On first use this downloads the runner tarball matching your OS/arch into `pkg/`. Cached for later `add`s. The download is verified against the SHA-256 checksum published in the release notes (skipped with a warning if no checksum can be determined).

### Pause / resume a runner

```sh
./runner.sh stop  octocat/hello-world   # offline on GitHub, no longer picks jobs
./runner.sh start octocat/hello-world   # back online
```

GitHub registration is kept across `stop`/`start`. Behavior across a reboot differs by OS:

- **macOS:** `stop` runs `launchctl unload -w`, and the `-w` flag persists the disabled state, so a stopped runner stays stopped after a reboot. A *started* runner comes back at the next **login** (not at boot) — it's a LaunchAgent (see [Running a reliable CI machine (macOS)](#running-a-reliable-ci-machine-macos)).
- **Linux:** `stop` runs only `systemctl stop`; it does **not** disable the unit. Because `svc.sh install` ran `systemctl enable`, the unit stays enabled, so a "stopped" runner **will start again at the next boot**. To keep it down across reboots, disable the unit yourself: `sudo systemctl disable <service-name>.service` (re-enable with `systemctl enable`, or just `./runner.sh start`). The service name is shown by `./runner.sh status <target>`.

### Fully remove a runner

```sh
./runner.sh remove octocat/hello-world
```

Does **all** of the following:
1. Stop the service
2. Uninstall the service unit (launchd plist or systemd unit file)
3. Call `config.sh remove` to unregister from GitHub
4. Delete the runner directory under `runners/`

No confirmation prompt. The runner is gone.

### Batch operations

`start`, `stop`, and `restart` accept `--all` to act on every runner in this
checkout at once (enumerated from `runners/*/`):

```sh
./runner.sh start   --all   # load every runner's service
./runner.sh stop    --all   # unload every runner's service
./runner.sh restart --all   # stop then start each one
```

`--all` and a target are mutually exclusive. One broken runner doesn't abort the
batch: each is attempted, a summary is printed, and the exit code is non-zero if
any failed.

### Move a runner between machines

The runner directory contains machine-specific credentials and can't be relocated. To move:

1. Old machine: `./runner.sh remove <target>`
2. New machine: `git clone …; ./runner.sh add <target>`

### Where to clone, moving the checkout, and updating

This checkout is the runtime home for every runner it manages, not a throwaway
working copy. The installed service units reference **absolute paths into this
directory** (the launchd plist / systemd unit point at `runners/<dir>/runsvc.sh`
here), and `runners/` holds each runner's credentials and `_work/` job
directory. Treat the checkout's location as permanent for as long as runners
exist.

- **Clone somewhere stable, local, and not file-synced.** A fixed path under your
  home or a project directory is ideal. Avoid `~/Downloads` (people clear it),
  and avoid iCloud-synced locations like `~/Documents` or `~/Desktop` on
  macOS — sync churning the live `runners/` files corrupts running runners.
- **Don't move, rename, or delete the checkout while runners exist.** The service
  units keep pointing at the old absolute path and the runner breaks. To
  relocate: `./runner.sh remove <target>` for each runner first, then move the
  checkout and `add` them again (or remove + re-add after moving).
- **Never run `git clean -xdf` in this checkout.** `runners/` is gitignored and
  `pkg/` holds only untracked downloads, so `clean -xdf` *deletes both* — wiping
  every runner's credentials
  and work directory — while the launchd/systemd services and the GitHub-side
  registrations live on, now orphaned. If it has already happened: unload the
  service manually (macOS: `launchctl unload -w
  ~/Library/LaunchAgents/<service-name>.plist`; Linux: `sudo systemctl disable
  --now <service-name>.service`), delete the leftover unit file, then remove the
  stale runner from GitHub under **Settings → Actions → Runners**.

**Updating the tool itself is safe.** `runner.sh`, `README.md`, and `USAGE.md`
are versioned; `runners/`, `pkg/`, and `runner.env` are gitignored and untouched
by Git. So a plain `git pull` upgrades the CLI without disturbing any running
runner, its credentials, or your local config:

```sh
git pull   # updates runner.sh & docs; runners/, pkg/, runner.env untouched
```

### Upgrade runner version

With the default `RUNNER_VERSION=latest`, fresh `add`s already use the newest release — nothing to do. If you pinned a version in `runner.env`, bump or drop the pin:
```sh
$EDITOR runner.env   # bump RUNNER_VERSION, or comment it out to track latest
```

For a one-off without editing `runner.env`, pass `--version` on the `add`:
```sh
./runner.sh add <target> --version 2.334.0   # or --version latest
```

To force-upgrade an existing runner (rather than waiting for self-update):
```sh
./runner.sh remove <target>
./runner.sh add <target>                      # add --version <ver> to pin
```

## Running a reliable CI machine (macOS)

On macOS each runner is installed as a per-user **LaunchAgent**
(`~/Library/LaunchAgents/<service-name>.plist`), not a system daemon. That has
consequences people hit when they repurpose a Mac mini as always-on CI:

- **Starts at login, not at boot.** The agent is loaded into your GUI login
  session. After a reboot the runner stays offline until you (or autologin) log
  in. `RunAtLoad` is set, so it starts as soon as the session loads — but the
  session has to exist first.
- **Stops on logout.** Logging out tears down the session and unloads the
  agent. Locking the screen does **not** — a locked-but-logged-in Mac keeps
  running jobs.
- **A sleeping Mac picks up nothing.** The listener can't poll GitHub while the
  machine is asleep, so queued jobs wait.

The plist has `RunAtLoad` but **no `KeepAlive`**, so launchd does not relaunch
the listener if it exits — within a session the runner host process
(`runsvc.sh` → `RunnerService.js`) is what keeps the listener up and restarts
per-job workers. A clean relaunch of the agent itself happens at the next load,
i.e. next login.

Checklist for an always-on runner box:

| Goal | How |
|---|---|
| Start without a human at the keyboard | Enable automatic login: System Settings → Users & Groups → Automatically log in as. |
| Never sleep | System Settings → Lock Screen / Energy, or `sudo pmset -a sleep 0; sudo pmset -a disksleep 0`. Display sleep is fine — only system/disk sleep stops jobs. |
| Stay logged in | Don't log out. Screen lock is fine (locking ≠ logout). |
| Laptops | Closing the lid sleeps by default. Keep it open, or configure clamshell/`pmset` to stay awake on AC. |

`caffeinate` is a quick ad-hoc alternative to keep a Mac awake for a session
(e.g. `caffeinate -dimsu` in a terminal) without changing system settings.

After a reboot, confirm the runner actually came back:
```sh
./runner.sh status <target>   # check the github: line reads online
```

## Customizing the job environment (PATH and env vars)

Jobs do **not** inherit your interactive shell's environment. At `add` time,
GitHub's `config.sh` snapshots the invoking shell's `PATH` into
`runners/<dir>/.path` (a single line) and a fixed set of variables (`LANG`,
`JAVA_HOME`, `ANDROID_HOME`, `NVM_BIN`, … — see `bin/env.sh` for the list) into
`runners/<dir>/.env` (`KEY=VALUE` lines). The service then re-exports that saved
`PATH` on start, so every job sees the environment as it was when you ran `add`.

**Symptom:** a tool you installed *after* `add` (e.g. a fresh `brew install`)
works in your terminal but fails with `command not found` inside Actions jobs —
because its directory isn't in the snapshotted `.path`.

**Fix** — edit the snapshot, then restart the runner:

1. Add the tool's directory to the single line in `runners/<dir>/.path`, or add
   a `KEY=VALUE` line to `runners/<dir>/.env`.
2. Restart so the service re-reads the files:
   ```sh
   ./runner.sh restart <target>
   ```

The directory name is `<owner>[-<repo>]` (slash → dash); see `./runner.sh
status <target>` for the exact `dir:` path.

## Workflow YAML

Use the default labels:
```yaml
jobs:
  build:
    runs-on: [self-hosted, macOS, ARM64]    # macOS Apple Silicon
    # runs-on: [self-hosted, Linux, X64]    # Linux x86_64
```

Or filter by your custom `RUNNER_LABELS`:
```yaml
jobs:
  build:
    runs-on: [self-hosted, gpu]
```

## Logs and runtime files

The front door for diagnostics is the `logs` command, which tails the runner's
newest **listener** log (the one that answers "why isn't my runner picking
jobs"):

```sh
./runner.sh logs octocat/hello-world      # last 100 lines of the newest listener log
./runner.sh logs octocat/hello-world -f   # last 50 lines, then follow live (Ctrl-C to stop)
```

It also prints where the service manager keeps its own logs (see below). The
underlying files live in each runner's own directory under `runners/`:

```
runners/octocat-hello-world/
├── _diag/         # runner diagnostic logs
├── _work/         # job checkouts and artifacts
├── config.sh      # GitHub-provided runner config tool
├── svc.sh         # GitHub-provided service installer
├── .runner        # registration metadata
├── .credentials   # auth credentials (sensitive)
└── .repo-label    # added by runner.sh, holds the original target name
```

Service-level logs:

- **macOS:** `~/Library/Logs/<service-name>/`
- **Linux:** `journalctl -u <service-name>.service` (the unit installed by `svc.sh` is system-level)

The service name is `actions.runner.<owner>[-<repo>].<runner-name>` and visible from `./runner.sh status <target>`.

## Troubleshooting

### Runner offline after reboot (macOS)

The LaunchAgent starts at **login**, not at boot, and a sleeping Mac polls
nothing. If a freshly rebooted Mac shows the runner offline, you're likely not
logged in (no autologin) or the machine slept. See [Running a reliable CI
machine (macOS)](#running-a-reliable-ci-machine-macos) for the autologin /
no-sleep checklist.

### `add` fails with "already exists"

Either you've already added this target, or a previous attempt left a stale directory.
```sh
./runner.sh remove <target>   # cleanly remove
./runner.sh add <target>      # try again
```

### `failed to get registration token`

The `gh` CLI is missing required scopes.
```sh
gh auth refresh -s repo            # repo-level
gh auth refresh -s repo,admin:org  # org-level
```

### Runner is offline on GitHub but `runner.sh list` says running

`list` shows only local service state, which can lie (a crash-looping or
token-revoked runner still loads). Confirm GitHub's view:

```sh
./runner.sh status <target>   # check the github: line
```

If `status` shows `running` locally but `github: offline` (or `not
registered`), the listener can't talk to GitHub — inspect why:

```sh
./runner.sh logs <target>     # newest listener log
```

If the `github:` line agrees the runner is online, the offline indicator you
saw is just GitHub's status field lagging (~1 minute) — wait and refresh the
repo Settings → Actions → Runners page.

### Linux `add` prompts for sudo but I want to install as a user service

Currently `runner.sh` follows the GitHub-provided `svc.sh`, which installs a **system-level** systemd unit (hence the sudo prompt). User-level systemd units are not yet supported — open an issue if you need this.

### Multiple machines, same hostname

By default each runner uses `hostname -s` as its display name. If two machines share that hostname (e.g. both `mbp`), set `RUNNER_NAME` in `runner.env` differently on each machine — or pass `--name` on the `add` for a quick one-off (`./runner.sh add <target> --name mbp-2`).

### Service unit exists but won't load

Start with the runner's own listener log:
```sh
./runner.sh logs <target>
```

Then check the service manager's view of the unit.

macOS:
```sh
launchctl print "gui/$(id -u)/<service-name>"
```

Linux:
```sh
sudo systemctl status <service-name>.service
sudo journalctl -u <service-name>.service -n 100
```

Force-reset:
```sh
./runner.sh remove <target>
./runner.sh add <target>
```

## Internals

- Each target maps to `runners/<owner>[-<repo>]/` — a self-contained, GitHub-provided runner installation. Slash in the target name is converted to dash for the directory.
- The service name is generated by GitHub's `config.sh` as `actions.runner.<owner>[-<repo>].<runner-name>`. `runner.sh` parses this from `svc.sh` at run time, so it stays correct across reconfiguration.
- Service backends:
  - **macOS:** `~/Library/LaunchAgents/<service-name>.plist`, loaded with `launchctl`. No sudo needed.
  - **Linux:** `/etc/systemd/system/<service-name>.service`, controlled with `systemctl`. Sudo required for install/start/stop/uninstall, but the runner process runs as the invoking user.
- GitHub-issued tokens (registration / removal) have short TTLs and are fetched fresh from `gh api` for each operation.
- `runner.env` is sourced as a bash script — don't paste untrusted content into it.
