# Contributing

Thanks for your interest in improving `gha-selfhosted-runners`.

## Reporting issues

Please open a [GitHub issue](https://github.com/kjmin-dev/gha-selfhosted-runners/issues) with:

- Your OS and architecture (e.g. `macOS 14 arm64`, `Ubuntu 22.04 x64`)
- The command you ran and its output
- `./runner.sh status <target>` output if relevant

## Pull requests

- Keep changes focused — one PR per logical change.
- Run `shellcheck runner.sh` before submitting.
- User-facing changes should update both `README.md` and `USAGE.md`.

## Areas welcoming help

- Verification on untested platforms (macOS Intel, Linux x64 / arm64)
- Windows support (PowerShell port)
- User-level systemd service support on Linux
