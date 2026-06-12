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

usage() {
    cat <<'EOF'
Usage: ./runner.sh <command> [args]

  add    <owner[/repo]>   Configure + install service + start
  start  <owner[/repo]>   Load service (installs if missing)
  stop   <owner[/repo]>   Unload service (keeps plist & GitHub registration)
  remove <owner[/repo]>   Stop + uninstall service + unregister + delete dir
  status <owner[/repo]>   Detail for one runner
  list                    All registered runners with state

Pass `owner` alone for an organization-level runner (e.g. `my-org`).
Pass `owner/repo` for a repository-level runner (e.g. `octocat/hello-world`).

Examples:
  ./runner.sh add    octocat/hello-world
  ./runner.sh add    my-org
  ./runner.sh stop   octocat/hello-world
  ./runner.sh start  octocat/hello-world
  ./runner.sh list
  ./runner.sh remove octocat/hello-world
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
    local target="${1:-}"; [ -n "$target" ] || { usage; exit 2; }
    command -v gh >/dev/null 2>&1 \
        || die "gh CLI not found — install it from https://cli.github.com and run 'gh auth login'"
    validate_target "$target"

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

    local -a config_args
    config_args=(--unattended --replace
        --url "$(target_url "$target")"
        --token "$token"
        --name "$name"
        --work _work)

    if [ -n "$RUNNER_LABELS" ]; then
        config_args+=(--labels "$RUNNER_LABELS")
    fi
    if [ "$(target_kind "$target")" = "org" ] && [ -n "$RUNNER_GROUP" ]; then
        config_args+=(--runnergroup "$RUNNER_GROUP")
    fi

    (cd "$dir" && ./config.sh "${config_args[@]}") || { rm -rf "$dir"; die "config.sh failed"; }

    echo "$target" > "${dir}/.repo-label"

    info "installing service and starting"
    (cd "$dir" && svc_install && svc_start)

    ok "added ${target}"
}

cmd_start() {
    local target="${1:-}"; [ -n "$target" ] || { usage; exit 2; }
    validate_target "$target"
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

cmd_stop() {
    local target="${1:-}"; [ -n "$target" ] || { usage; exit 2; }
    validate_target "$target"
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

cmd_remove() {
    local target="${1:-}"; [ -n "$target" ] || { usage; exit 2; }
    validate_target "$target"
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
    local target="${1:-}"; [ -n "$target" ] || { usage; exit 2; }
    validate_target "$target"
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
}

cmd_list() {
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

case "${1:-help}" in
    add)    shift; cmd_add    "${1:-}" ;;
    start)  shift; cmd_start  "${1:-}" ;;
    stop)   shift; cmd_stop   "${1:-}" ;;
    remove) shift; cmd_remove "${1:-}" ;;
    status) shift; cmd_status "${1:-}" ;;
    list)   cmd_list ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
esac
