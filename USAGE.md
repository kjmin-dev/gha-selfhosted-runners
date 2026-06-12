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
| `add` | `<target>` | Auto-download tarball → extract → `config.sh` → install service → start |
| `start` | `<target>` | Load service (install service unit if missing) |
| `stop` | `<target>` | Unload service. Service unit and GitHub registration kept. |
| `remove` | `<target>` | Stop → uninstall service unit → unregister from GitHub → delete runner directory |
| `status` | `<target>` | Detail for one runner |
| `list` | — | All runners managed in this checkout |
| `help` | — | Usage string |

State values shown by `list`/`status`:

- `running` — service loaded, runner online
- `stopped (unit installed)` — service unit present but unloaded. `start` resumes.
- `off` — no service unit. `start` will install one, or use `add` for a fresh setup.

All commands are idempotent.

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

GitHub registration is kept across `stop`/`start`. Survives reboots according to the service manager's policy (launchd `-w` flag persists disable state across reboots; systemd respects the enable/disable from `svc.sh`).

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

Start everything in this checkout:
```sh
for f in runners/*/.repo-label; do
    ./runner.sh start "$(cat "$f")"
done
```

Stop everything:
```sh
for f in runners/*/.repo-label; do
    ./runner.sh stop "$(cat "$f")"
done
```

### Move a runner between machines

The runner directory contains machine-specific credentials and can't be relocated. To move:

1. Old machine: `./runner.sh remove <target>`
2. New machine: `git clone …; ./runner.sh add <target>`

### Upgrade runner version

With the default `RUNNER_VERSION=latest`, fresh `add`s already use the newest release — nothing to do. If you pinned a version in `runner.env`, bump or drop the pin:
```sh
$EDITOR runner.env   # bump RUNNER_VERSION, or comment it out to track latest
```

To force-upgrade an existing runner (rather than waiting for self-update):
```sh
./runner.sh remove <target>
./runner.sh add <target>
```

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

Each runner has its own directory under `runners/`:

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
- **Linux:** `journalctl --user-unit <service-name>` (if user service) or `journalctl -u <service-name>` (if system service)

The service name is `actions.runner.<owner>[-<repo>].<runner-name>` and visible from `./runner.sh status <target>`.

## Troubleshooting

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

GitHub's runner status field is cached for ~1 minute. Wait, then refresh the repo Settings → Actions → Runners page.

### Linux `add` prompts for sudo but I want to install as a user service

Currently `runner.sh` follows the GitHub-provided `svc.sh`, which installs a **system-level** systemd unit (hence the sudo prompt). User-level systemd units are not yet supported — open an issue if you need this.

### Multiple machines, same hostname

By default each runner uses `hostname -s` as its display name. If two machines share that hostname (e.g. both `mbp`), set `RUNNER_NAME` in `runner.env` differently on each machine.

### Service unit exists but won't load

Check the underlying error:

macOS:
```sh
launchctl print "gui/$(id -u)/<service-name>"
tail -50 ~/Library/Logs/<service-name>/*.log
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
