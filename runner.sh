#!/usr/bin/env bash
# Manage multiple GitHub Actions self-hosted runners (one per repo or org).
set -eo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="${ROOT}/pkg"
RUNNERS_DIR="${ROOT}/runners"
ENV_FILE="${ROOT}/runner.env"

# Defaults (overridable via runner.env)
DEFAULT_RUNNER_VERSION="latest"

# Source user config if present
if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

RUNNER_VERSION="${RUNNER_VERSION:-$DEFAULT_RUNNER_VERSION}"
RUNNER_NAME="${RUNNER_NAME:-}"
RUNNER_LABELS="${RUNNER_LABELS:-}"
RUNNER_GROUP="${RUNNER_GROUP:-}"

die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[i] $*"; }
ok()   { echo "[OK] $*"; }

# Reject an unrecognized option with a consistent message. If it looks like a
# known flag in the unsupported `--flag=value` form (we only accept the
# two-token `--flag value` form), point at the correct spelling instead.
die_unknown_option() {
    local opt="$1"; shift
    local known
    for known in "$@"; do
        case "$opt" in
            "${known}="*) die "unknown option: '${opt}' (use ${known} <value>)" ;;
        esac
    done
    die "unknown option: '${opt}' (run './runner.sh help')"
}

# Strict single-target parser shared by start/stop/remove/status: exactly one
# positional target, no options. Missing target -> usage/exit 2 (misuse);
# extra positional or any option -> die. Sets the global TARGET to the
# validated value (avoids command substitution so usage stays on stdout and
# exit codes propagate cleanly under set -e).
parse_single_target() {
    TARGET=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -*) die_unknown_option "$1" ;;
            *)
                if [ -z "$TARGET" ]; then
                    TARGET="$1"
                else
                    die "unexpected argument: '$1'"
                fi
                ;;
        esac
        shift
    done
    [ -n "$TARGET" ] || { usage; exit 2; }
    validate_target "$TARGET"
}

# Parser for the batch-capable commands (start/stop/restart): exactly one
# positional target OR the --all flag, never both. Sets globals TARGET and ALL
# (ALL=1 when --all was given, else 0). Missing both -> usage/exit 2; combining
# --all with a target, or any other option/extra positional -> die. Built on
# parse_single_target's conventions so wording stays consistent.
parse_target_or_all() {
    TARGET=""; ALL=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --all)
                [ "$ALL" -eq 0 ] || die "unexpected argument: '--all'"
                ALL=1
                ;;
            # --all takes no value, so don't offer die_unknown_option's
            # "--flag <value>" respelling for it
            -*) die_unknown_option "$1" ;;
            *)
                if [ -n "$TARGET" ]; then
                    die "unexpected argument: '$1'"
                fi
                TARGET="$1"
                ;;
        esac
        shift
    done
    if [ "$ALL" -eq 1 ] && [ -n "$TARGET" ]; then
        die "cannot combine --all with a target"
    fi
    if [ "$ALL" -eq 0 ]; then
        [ -n "$TARGET" ] || { usage; exit 2; }
        validate_target "$TARGET"
    fi
}

# Label for a runner directory: its .repo-label content if present, else the
# directory basename. Same fallback cmd_list uses, so batch ops address runners
# by the identifier the user sees.
dir_label() {
    local d="$1"
    if [ -f "${d%/}/.repo-label" ]; then
        cat "${d%/}/.repo-label"
    else
        basename "$d"
    fi
}

# Run a single-target command function against every registered runner, one per
# directory under runners/. Usage: run_all <verb> <fn>, e.g. run_all started
# do_start. Each target runs in a subshell so a die (exit 1) in one is
# contained and the batch continues; failures are collected and summarized.
# Returns 1 if any target failed, 0 otherwise (0 too when there are no
# runners). Note the `if ! ( … )` form: it keeps set -e from aborting on a
# failing subshell.
run_all() {
    local verb="$1" fn="$2"
    if [ ! -d "$RUNNERS_DIR" ] || [ -z "$(ls -A "$RUNNERS_DIR" 2>/dev/null)" ]; then
        info "no runners registered"
        return 0
    fi
    local count=0 failed=0 d label
    local failures=""
    for d in "$RUNNERS_DIR"/*/; do
        [ -d "$d" ] || continue
        label=$(dir_label "$d")
        count=$((count + 1))
        info "--- ${label}"
        if ! ( "$fn" "$label" ); then
            failed=$((failed + 1))
            failures="${failures}${failures:+, }${label}"
        fi
    done
    if [ "$count" -eq 0 ]; then
        info "no runners registered"
        return 0
    fi
    if [ "$failed" -gt 0 ]; then
        echo "[!] ${failed} of ${count} runner(s) failed: ${failures}" >&2
        return 1
    fi
    ok "${verb} ${count} runner(s)"
    return 0
}

usage() {
    cat <<'EOF'
Usage: ./runner.sh <command> [args]

  add    <owner[/repo]>   Configure + install service + start
           [--labels <csv>]    Extra labels (comma-separated, no spaces)
           [--name <name>]     Runner display name (no spaces)
           [--group <group>]   Runner group (org targets only)
           [--version <ver>]   Runner version ('latest' or e.g. 2.334.0)
  start   <owner[/repo]> | --all   Load service (installs if missing)
  stop    <owner[/repo]> | --all   Unload service (keeps plist & GitHub registration)
  restart <owner[/repo]> | --all   Stop then start (e.g. after editing .path/.env)
  remove  <owner[/repo]>   Stop + uninstall service + unregister + delete dir
  status <owner[/repo]>   Detail for one runner (local + GitHub-side state)
  logs   <owner[/repo]>   Tail the runner's listener log (add -f to follow)
  list                    All registered runners with state

Pass `owner` alone for an organization-level runner (e.g. `my-org`).
Pass `owner/repo` for a repository-level runner (e.g. `octocat/hello-world`).

Add flags override runner.env for that invocation (flag > runner.env > default).

Examples:
  ./runner.sh add     octocat/hello-world
  ./runner.sh add     octocat/hello-world --labels gpu,m1 --name mac-gpu-1
  ./runner.sh add     my-org --group Default
  ./runner.sh stop    octocat/hello-world
  ./runner.sh start   octocat/hello-world
  ./runner.sh start   --all
  ./runner.sh restart octocat/hello-world
  ./runner.sh list
  ./runner.sh remove  octocat/hello-world
EOF
}

# ---- Platform detection ----
detect_os() {
    case "$(uname -s)" in
        Darwin) echo "osx" ;;
        Linux)  echo "linux" ;;
        *) die "unsupported OS: $(uname -s) (only macOS and Linux are supported)" ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo "arm64" ;;
        x86_64)        echo "x64" ;;
        *) die "unsupported arch: $(uname -m)" ;;
    esac
}

platform() { echo "$(detect_os)-$(detect_arch)"; }

resolve_runner_version() {
    if [ "$RUNNER_VERSION" = "latest" ]; then
        local tag
        tag=$(gh api repos/actions/runner/releases/latest --jq .tag_name) \
            || die "failed to resolve latest runner version (check network, or pin RUNNER_VERSION=2.334.0 in runner.env)"
        RUNNER_VERSION="${tag#v}"
        [[ "$RUNNER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
            || die "unexpected latest release tag: '${tag}' (pin RUNNER_VERSION in runner.env)"
        info "runner version: ${RUNNER_VERSION} (latest)"
    else
        [[ "$RUNNER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
            || die "invalid RUNNER_VERSION: '${RUNNER_VERSION}' (expected 'latest' or a version like 2.334.0)"
        info "runner version: ${RUNNER_VERSION}"
    fi
}

tarball_path() {
    echo "${PKG_DIR}/actions-runner-$(platform)-${RUNNER_VERSION}.tar.gz"
}

release_sha() {
    # Release notes embed per-asset checksums as:
    #   <!-- BEGIN SHA osx-arm64 -->[64 hex chars]<!-- END SHA osx-arm64 -->
    local plat; plat=$(platform)
    gh api "repos/actions/runner/releases/tags/v${RUNNER_VERSION}" --jq .body 2>/dev/null \
        | sed -n "s/.*<!-- BEGIN SHA ${plat} -->\([0-9a-fA-F]\{64\}\)<!-- END SHA ${plat} -->.*/\1/p" \
        | head -1
}

verify_tarball() {
    local file="$1"
    local expected; expected=$(release_sha || true)
    if [ -z "$expected" ]; then
        info "no published checksum found for v${RUNNER_VERSION} — skipping SHA-256 verification"
        return 0
    fi
    # published hash casing is not guaranteed; shasum prints lowercase
    expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
    local -a sha_cmd
    if command -v shasum >/dev/null 2>&1; then
        sha_cmd=(shasum -a 256)
    elif command -v sha256sum >/dev/null 2>&1; then
        sha_cmd=(sha256sum)
    else
        info "no shasum/sha256sum available — skipping SHA-256 verification"
        return 0
    fi
    local actual; actual=$("${sha_cmd[@]}" "$file" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        rm -f "$file"
        die "SHA-256 mismatch for $(basename "$file") (expected ${expected}, got ${actual}) — retry the download"
    fi
    info "SHA-256 checksum verified"
}

ensure_tarball() {
    local tb; tb=$(tarball_path)
    if [ -f "$tb" ]; then
        return 0
    fi
    mkdir -p "$PKG_DIR"
    local url
    url="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-$(platform)-${RUNNER_VERSION}.tar.gz"
    local tmp="${tb}.tmp.$$"
    info "downloading $(basename "$tb")"
    info "  from ${url}"
    local -a curl_opts
    curl_opts=(-fL)
    if [ -t 2 ]; then
        curl_opts+=(--progress-bar)
    else
        curl_opts+=(-sS)
    fi
    curl "${curl_opts[@]}" -o "$tmp" "$url" \
        || { rm -f "$tmp"; die "failed to download runner tarball (check version v${RUNNER_VERSION} and network)"; }
    verify_tarball "$tmp"
    mv "$tmp" "$tb"
}

# ---- Target (org vs repo) ----
validate_target() {
    [[ "$1" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$ ]] \
        || die "invalid target: '$1' (expected 'owner' for org or 'owner/repo' for repo)"
}

target_kind() {
    if [[ "$1" == */* ]]; then echo "repo"; else echo "org"; fi
}

target_dir() {
    echo "${RUNNERS_DIR}/${1//\//-}"
}

target_url() { echo "https://github.com/$1"; }

reg_token() {
    local target="$1"
    if [ "$(target_kind "$target")" = "org" ]; then
        gh api -X POST "orgs/${target}/actions/runners/registration-token" --jq '.token'
    else
        gh api -X POST "repos/${target}/actions/runners/registration-token" --jq '.token'
    fi
}

remove_tok() {
    local target="$1"
    if [ "$(target_kind "$target")" = "org" ]; then
        gh api -X POST "orgs/${target}/actions/runners/remove-token" --jq '.token' 2>/dev/null
    else
        gh api -X POST "repos/${target}/actions/runners/remove-token" --jq '.token' 2>/dev/null
    fi
}

# ---- Service helpers (macOS launchd / Linux systemd) ----
svc_name_for_dir() {
    [ -f "$1/svc.sh" ] || { echo ""; return; }
    sed -n 's/^SVC_NAME="\(.*\)"$/\1/p' "$1/svc.sh" | head -1
}

# Extract the registered runner name (agentName) from a runner dir's .runner
# JSON file. The file may start with a UTF-8 BOM and is pretty-printed, so we
# parse line-by-line rather than expecting a single-line document.
runner_agent_name() {
    local dir="$1"
    [ -f "$dir/.runner" ] || return 1
    sed -n 's/.*"agentName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$dir/.runner" | head -1
}

# Print the GitHub-side state of one runner, given a target and its agent name.
# Robust to API errors: emits "unavailable" plus a hint instead of failing, so
# callers can stay exit 0. Matches the runner by name in bash (not in jq) to
# avoid injecting the name into the jq program.
github_runner_state() {
    local target="$1" name="$2" scope api_path tsv
    if [ "$(target_kind "$target")" = "org" ]; then
        scope="orgs"
    else
        scope="repos"
    fi
    api_path="${scope}/${target}/actions/runners?per_page=100"
    if ! tsv=$(gh api "$api_path" --jq '.runners[] | [.name, .status, (.busy|tostring)] | @tsv' 2>/dev/null); then
        echo "github:     unavailable (gh api failed)"
        echo "            (missing scopes or network? check 'gh auth status')"
        return 0
    fi
    local r_name r_status r_busy
    while IFS=$'\t' read -r r_name r_status r_busy; do
        [ "$r_name" = "$name" ] || continue
        if [ "$r_status" = "online" ]; then
            if [ "$r_busy" = "true" ]; then
                echo "github:     online (busy)"
            else
                echo "github:     online (idle)"
            fi
        else
            echo "github:     offline"
        fi
        return 0
    done <<EOF
$tsv
EOF
    echo "github:     not registered"
}

is_loaded() {
    local svc="$1"
    case "$(uname -s)" in
        Darwin) launchctl list 2>/dev/null | awk '{print $3}' | grep -Fxq "$svc" ;;
        Linux)  systemctl is-active --quiet "${svc}.service" 2>/dev/null ;;
    esac
}

service_path() {
    local svc="$1"
    case "$(uname -s)" in
        Darwin) echo "${HOME}/Library/LaunchAgents/${svc}.plist" ;;
        Linux)  echo "/etc/systemd/system/${svc}.service" ;;
    esac
}

svc_install() {
    if [ "$(uname -s)" = "Linux" ]; then
        info "Linux service install requires sudo"
        sudo ./svc.sh install "$USER"
    else
        ./svc.sh install
    fi
}

svc_start() {
    if [ "$(uname -s)" = "Linux" ]; then
        sudo ./svc.sh start
    else
        ./svc.sh start
    fi
}

svc_uninstall() {
    if [ "$(uname -s)" = "Linux" ]; then
        sudo ./svc.sh uninstall
    else
        ./svc.sh uninstall
    fi
}

svc_stop_only() {
    local svc="$1" plist; plist=$(service_path "$svc")
    case "$(uname -s)" in
        Darwin) launchctl unload -w "$plist" || info "launchctl unload returned non-zero, continuing" ;;
        Linux)  sudo systemctl stop "${svc}.service" || info "systemctl stop returned non-zero, continuing" ;;
    esac
}

# ---- Commands ----
cmd_add() {
    # Parse: first non-flag positional = target; per-invocation overrides via
    # two-token flags. Flags win over runner.env, which wins over defaults.
    local target=""
    local opt_labels="" opt_name="" opt_group="" opt_version=""
    local set_labels=0 set_name=0 set_group=0 set_version=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --labels)  [ $# -ge 2 ] || die "missing value for --labels";  opt_labels="$2";  set_labels=1;  shift 2; continue ;;
            --name)    [ $# -ge 2 ] || die "missing value for --name";    opt_name="$2";    set_name=1;    shift 2; continue ;;
            --group)   [ $# -ge 2 ] || die "missing value for --group";   opt_group="$2";   set_group=1;   shift 2; continue ;;
            --version) [ $# -ge 2 ] || die "missing value for --version"; opt_version="$2"; set_version=1; shift 2; continue ;;
            -*) die_unknown_option "$1" --labels --name --group --version ;;
            *)
                if [ -z "$target" ]; then
                    target="$1"
                else
                    die "unexpected argument: '$1'"
                fi
                ;;
        esac
        shift
    done
    [ -n "$target" ] || { usage; exit 2; }

    command -v gh >/dev/null 2>&1 \
        || die "gh CLI not found — install it from https://cli.github.com and run 'gh auth login'"
    validate_target "$target"

    # Merge precedence: flag > runner.env > default. Each flag overrides only
    # for this invocation.
    [ "$set_labels" -eq 1 ]  && RUNNER_LABELS="$opt_labels"
    [ "$set_name" -eq 1 ]    && RUNNER_NAME="$opt_name"
    [ "$set_group" -eq 1 ]   && RUNNER_GROUP="$opt_group"
    [ "$set_version" -eq 1 ] && RUNNER_VERSION="$opt_version"

    # Validate merged values once, so the same rules cover flags and runner.env.
    if [ -n "$RUNNER_LABELS" ]; then
        case "$RUNNER_LABELS" in
            *[[:space:]]*) die "invalid labels: '$RUNNER_LABELS' (comma-separated, no spaces)" ;;
        esac
    fi
    if [ -n "$RUNNER_NAME" ]; then
        case "$RUNNER_NAME" in
            *[[:space:]]*) die "invalid runner name: '$RUNNER_NAME' (no spaces)" ;;
        esac
    fi

    local kind; kind=$(target_kind "$target")
    # A runner group is org-level only. A flag deserves loud feedback (a stray
    # --group on a repo target is almost certainly a mistake); runner.env keeps
    # its historical silent-ignore for back-compat.
    if [ "$set_group" -eq 1 ] && [ "$kind" != "org" ]; then
        die "--group is only valid for org targets (got repo target '$target')"
    fi

    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] && die "already exists: $dir (run './runner.sh remove $target' first)"

    resolve_runner_version

    info "fetching registration token from GitHub"
    local token
    token=$(reg_token "$target") || die "failed to get registration token (check 'gh auth status' and required scopes)"

    ensure_tarball
    local tb; tb=$(tarball_path)

    info "creating ${dir}"
    mkdir -p "$dir"
    info "extracting $(basename "$tb")"
    tar -xzf "$tb" -C "$dir"

    local name="${RUNNER_NAME:-$(hostname -s)}"
    info "registering runner '${name}' to ${target}"
    [ -n "$RUNNER_LABELS" ] && info "  labels: ${RUNNER_LABELS}"
    if [ "$kind" = "org" ] && [ -n "$RUNNER_GROUP" ]; then
        info "  group:  ${RUNNER_GROUP}"
    fi

    local -a config_args
    config_args=(--unattended --replace
        --url "$(target_url "$target")"
        --token "$token"
        --name "$name"
        --work _work)

    if [ -n "$RUNNER_LABELS" ]; then
        config_args+=(--labels "$RUNNER_LABELS")
    fi
    if [ "$kind" = "org" ] && [ -n "$RUNNER_GROUP" ]; then
        config_args+=(--runnergroup "$RUNNER_GROUP")
    fi

    (cd "$dir" && ./config.sh "${config_args[@]}") || { rm -rf "$dir"; die "config.sh failed"; }

    echo "$target" > "${dir}/.repo-label"

    info "installing service and starting"
    (cd "$dir" && svc_install && svc_start)

    ok "added ${target}"
}

# Start one runner by target. Operation only — argument parsing lives in the
# command wrappers so this is reusable from run_all and cmd_restart.
do_start() {
    local target="$1"
    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] || die "not found: $dir (use 'add' first)"

    local svc; svc=$(svc_name_for_dir "$dir")
    [ -n "$svc" ] || die "svc.sh in $dir has no SVC_NAME"
    local svc_file; svc_file=$(service_path "$svc")

    if [ ! -f "$svc_file" ]; then
        info "service unit missing — installing"
        (cd "$dir" && svc_install)
    fi

    if is_loaded "$svc"; then
        info "already running: ${svc}"
    else
        (cd "$dir" && svc_start)
    fi
}

# Stop one runner by target. Operation only (see do_start). Tolerates a runner
# that is not currently running.
do_stop() {
    local target="$1"
    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] || die "not found: $dir"

    local svc; svc=$(svc_name_for_dir "$dir")
    [ -n "$svc" ] || die "svc.sh in $dir has no SVC_NAME"

    if is_loaded "$svc"; then
        svc_stop_only "$svc"
        ok "stopped: ${svc}"
    else
        info "not running: ${svc}"
    fi
}

cmd_start() {
    parse_target_or_all "$@"
    if [ "$ALL" -eq 1 ]; then
        run_all started do_start
    else
        do_start "$TARGET"
    fi
}

cmd_stop() {
    parse_target_or_all "$@"
    if [ "$ALL" -eq 1 ]; then
        run_all stopped do_stop
    else
        do_stop "$TARGET"
    fi
}

# Restart = stop (tolerating not-running) then start, composed from the
# existing operations — no service logic duplicated here.
do_restart() {
    local target="$1"
    do_stop "$target"
    do_start "$target"
}

cmd_restart() {
    parse_target_or_all "$@"
    if [ "$ALL" -eq 1 ]; then
        run_all restarted do_restart
    else
        do_restart "$TARGET"
    fi
}

cmd_remove() {
    parse_single_target "$@"; local target="$TARGET"
    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] || die "not found: $dir"

    local svc; svc=$(svc_name_for_dir "$dir")
    local svc_file=""
    [ -n "$svc" ] && svc_file=$(service_path "$svc")

    if [ -n "$svc" ] && is_loaded "$svc"; then
        info "stopping service"
        svc_stop_only "$svc"
    fi

    if [ -f "${dir}/svc.sh" ] && [ -n "$svc_file" ] && [ -f "$svc_file" ]; then
        info "uninstalling service unit"
        (cd "$dir" && svc_uninstall) || info "svc.sh uninstall failed (continuing)"
    fi

    info "unregistering from GitHub"
    local tok; tok=$(remove_tok "$target" || true)
    if [ -n "$tok" ] && [ -f "${dir}/config.sh" ]; then
        (cd "$dir" && ./config.sh remove --token "$tok") || info "config.sh remove failed (already gone?)"
    else
        info "skipped config.sh remove (no token or no config.sh)"
    fi

    info "deleting ${dir}"
    rm -rf "$dir"

    ok "removed ${target}"
}

cmd_status() {
    parse_single_target "$@"; local target="$TARGET"
    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] || die "not found: $dir"

    local svc; svc=$(svc_name_for_dir "$dir")
    local svc_file=""
    [ -n "$svc" ] && svc_file=$(service_path "$svc")

    echo "target:     ${target}"
    echo "kind:       $(target_kind "$target")"
    echo "dir:        ${dir}"
    echo "service:    ${svc:-<none>}"
    if [ -n "$svc_file" ] && [ -f "$svc_file" ]; then
        echo "unit file:  ${svc_file} (installed)"
    else
        echo "unit file:  (not installed)"
    fi
    if [ -n "$svc" ] && is_loaded "$svc"; then
        echo "state:      running"
    else
        echo "state:      not running"
    fi

    # GitHub-side state: local service state alone can lie (a crash-looping or
    # token-revoked runner still shows "running"). Never let API issues fail
    # status — degrade gracefully and keep exit 0.
    local agent
    if ! agent=$(runner_agent_name "$dir") || [ -z "$agent" ]; then
        echo "github:     unknown (no registration metadata)"
    else
        github_runner_state "$target" "$agent"
    fi
}

cmd_list() {
    [ $# -eq 0 ] || die "unexpected argument: '$1'"
    if [ ! -d "$RUNNERS_DIR" ] || [ -z "$(ls -A "$RUNNERS_DIR" 2>/dev/null)" ]; then
        info "no runners registered"
        return
    fi
    printf "%-40s %-12s %-50s %s\n" "TARGET" "KIND" "SERVICE" "STATE"
    for d in "$RUNNERS_DIR"/*/; do
        [ -d "$d" ] || continue
        local label
        if [ -f "${d}.repo-label" ]; then
            label=$(cat "${d}.repo-label")
        else
            label=$(basename "$d")
        fi
        local kind; kind=$(target_kind "$label")
        local svc; svc=$(svc_name_for_dir "$d")
        [ -n "$svc" ] || svc="?"
        local svc_file=""; [ -n "$svc" ] && svc_file=$(service_path "$svc")
        local state
        if [ -n "$svc" ] && is_loaded "$svc"; then
            state="running"
        elif [ -n "$svc_file" ] && [ -f "$svc_file" ]; then
            state="stopped (unit installed)"
        else
            state="off"
        fi
        printf "%-40s %-12s %-50s %s\n" "$label" "$kind" "$svc" "$state"
    done
}

cmd_logs() {
    local target="" follow=0
    while [ $# -gt 0 ]; do
        case "$1" in
            -f|--follow) follow=1 ;;
            -*) die "unknown option: '$1' (only -f/--follow is accepted)" ;;
            *)
                if [ -z "$target" ]; then
                    target="$1"
                else
                    die "unexpected argument: '$1'"
                fi
                ;;
        esac
        shift
    done
    [ -n "$target" ] || { usage; exit 2; }
    validate_target "$target"
    local dir; dir=$(target_dir "$target")
    [ -d "$dir" ] || die "not found: $dir (use 'add' first)"

    local svc; svc=$(svc_name_for_dir "$dir")

    # Pointer to service-level logs (where launchd/systemd capture stdout/stderr).
    case "$(uname -s)" in
        Darwin) info "service logs: ~/Library/Logs/${svc:-<service-name>}/" ;;
        Linux)  info "service logs: journalctl -u ${svc:-<service-name>}.service" ;;
    esac

    # Newest listener log answers "why isn't my runner picking jobs" (Worker_*
    # logs are per-job). Runner_* filenames are timestamp-formatted with no
    # spaces, so `ls -t | head -1` is safe. `|| true` keeps pipefail from
    # tripping when _diag has no matching files yet.
    local log
    # ls -t is intentional here; Runner_* names are timestamped and space-free.
    # shellcheck disable=SC2012
    log=$(ls -t "$dir"/_diag/Runner_*.log 2>/dev/null | head -1 || true)
    if [ -z "$log" ]; then
        info "no listener log yet in ${dir}/_diag/ (runner may not have started)"
        return 0
    fi

    if [ "$follow" -eq 1 ]; then
        echo "==> ${log} <=="
        # Ctrl-C is the normal exit path for -f; don't let set -e turn the
        # resulting SIGINT into a noisy failure.
        trap 'exit 0' INT
        tail -n 50 -f "$log"
    else
        echo "==> ${log} <=="
        tail -n 100 "$log"
    fi
}

case "${1:-help}" in
    add)     shift; cmd_add     "$@" ;;
    start)   shift; cmd_start   "$@" ;;
    stop)    shift; cmd_stop    "$@" ;;
    restart) shift; cmd_restart "$@" ;;
    remove)  shift; cmd_remove  "$@" ;;
    status)  shift; cmd_status  "$@" ;;
    list)    shift; cmd_list    "$@" ;;
    logs)    shift; cmd_logs    "$@" ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
esac
