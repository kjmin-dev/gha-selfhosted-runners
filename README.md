# gha-selfhosted-runners

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux-blue)

Manage multiple GitHub Actions self-hosted runners on a single machine with one CLI.

GitHub Actions binds each self-hosted runner instance to a single scope — one repository or one organization. To serve multiple targets from one machine, you need multiple isolated runner instances. This repo automates that: one `runner.sh` CLI, one runner per target, each with its own service unit (launchd on macOS, systemd on Linux) so they start, stop, and run independently.

Works for both repository-level and organization-level runners.

## Requirements

- macOS (Intel or Apple Silicon) or Linux (x64 or arm64)
- [`gh` CLI](https://cli.github.com/) authenticated with `repo` scope (and `admin:org` for org-level runners)
- `curl`, `tar`, `bash`

Verify:
```sh
gh auth status
```

If scopes are missing:
```sh
gh auth refresh -s repo            # for repo-level runners
gh auth refresh -s repo,admin:org  # also needed for org-level
```

## Quick start

```sh
git clone https://github.com/kjmin-dev/gha-selfhosted-runners.git
cd gha-selfhosted-runners
```

Clone into a **stable, permanent, non-synced** location — this checkout becomes the runtime home for every runner (see [Where to clone, moving the checkout, and updating](./USAGE.md#where-to-clone-moving-the-checkout-and-updating)).

```sh
# (optional) customize version, labels, etc.
cp runner.env.example runner.env
$EDITOR runner.env

# Add a repo-level runner
./runner.sh add octocat/hello-world

# ...or an org-level runner (no slash → org)
./runner.sh add my-org

# Check state
./runner.sh list
```

On first use, `add` downloads the runner tarball matching your OS/arch into `pkg/` and caches it for later — the newest runner release by default (pin with `RUNNER_VERSION` in `runner.env`).

Use the runner in a workflow:
```yaml
jobs:
  build:
    runs-on: [self-hosted, macOS, ARM64]  # or [self-hosted, Linux, X64], etc.
```

## CLI overview

| Command | Effect |
|---|---|
| `./runner.sh add    <target>` `[--labels <csv>] [--name <name>] [--group <group>] [--version <ver>]` | Download tarball if needed, configure, install service, start. Flags override `runner.env` for this `add` only. |
| `./runner.sh start   <target>` \| `--all` | Load service unit (install if missing). `--all` = every runner. |
| `./runner.sh stop    <target>` \| `--all` | Unload service unit (registration kept). `--all` = every runner. |
| `./runner.sh restart <target>` \| `--all` | Stop then start (e.g. after editing a runner's `.path`/`.env`) |
| `./runner.sh remove  <target>` | Stop, uninstall unit, unregister from GitHub, delete directory |
| `./runner.sh status <target>` | Show one runner's local service state and GitHub-side state |
| `./runner.sh logs   <target>` | Tail the runner's listener log (`-f` to follow) |
| `./runner.sh list` | All runners managed by this checkout (local view) |

`<target>` is either `owner` (organization) or `owner/repo` (repository). Re-running `start`, `stop`, or `restart` is safe (idempotent); `add` refuses a target that already exists, and `remove` refuses one that doesn't.

See [USAGE.md](./USAGE.md) for scenarios, configuration details, troubleshooting, and internals.

## Configuration

Copy `runner.env.example` to `runner.env` and tweak. Main variables: `RUNNER_VERSION` (default `latest`), `RUNNER_NAME`, `RUNNER_LABELS`, `RUNNER_GROUP`. See [USAGE.md → Configuration](./USAGE.md#configuration) for full descriptions.

To configure runners differently without editing `runner.env` between adds, pass per-runner overrides as flags to `add` (`--labels`, `--name`, `--group`, `--version`); precedence is flag > `runner.env` > default.

`runner.env` is gitignored — your local config never leaks.

## OS support

| Platform | Service manager | Verified |
|---|---|---|
| macOS arm64 (Apple Silicon) | launchd (user) | ✅ |
| macOS x64 (Intel) | launchd (user) | — |
| Linux x64 / arm64 | systemd (system, sudo) | — |

Unverified combinations are expected to work — reports welcome via [issues](https://github.com/kjmin-dev/gha-selfhosted-runners/issues).

On Linux, `add`/`start`/`stop`/`remove` will prompt for sudo when manipulating the systemd unit. The runner itself runs as the invoking user.

On macOS, runners are per-user LaunchAgents: they start at **login** (not at boot) and a sleeping Mac picks up no jobs — keep the machine awake and logged in. See [Running a reliable CI machine (macOS)](./USAGE.md#running-a-reliable-ci-machine-macos). Jobs use the `PATH`/env snapshotted at `add` time, not your current shell — see [Customizing the job environment](./USAGE.md#customizing-the-job-environment-path-and-env-vars).

Windows is not supported (it needs a separate PowerShell implementation — PRs welcome).

## Security notes

- A self-hosted runner executes arbitrary code from your workflows. Only register against repos/orgs you trust.
- Never use self-hosted runners on **public repos** unless fork PR builds are restricted — a fork could submit malicious workflow code. See GitHub's [self-hosted runner security guidance](https://docs.github.com/en/actions/hosting-your-own-runners/managing-self-hosted-runners/about-self-hosted-runners#self-hosted-runner-security).
- `gh` tokens are not stored by this script. Tokens are fetched fresh per operation and passed only to `config.sh`.

## Contributing

Issues and PRs welcome — see [CONTRIBUTING.md](./CONTRIBUTING.md).

## License

MIT — see [LICENSE](./LICENSE).
