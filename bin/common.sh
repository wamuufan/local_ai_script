#!/usr/bin/env bash
# ==============================================================================
#  bin/common.sh — Common Constants, Utilities & Logging Helpers
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# GLOBAL CONSTANTS
# ------------------------------------------------------------------------------
if [[ -f "${SCRIPT_DIR:-.}/VERSION" ]]; then
    readonly SCRIPT_VERSION="$(tr -d '[:space:]' < "${SCRIPT_DIR:-.}/VERSION")"
else
    readonly SCRIPT_VERSION="0.1.0-beta"
fi
readonly BASE_DIR="${HOME}/.local/containers"
readonly BASE_IMAGE="docker.io/library/ubuntu:26.04"

# ------------------------------------------------------------------------------
# TOOL METADATA (filled in by bin/tools/<tool>.sh; every entry is optional)
# ------------------------------------------------------------------------------
declare -gA TOOL_TITLE=()         # Display name
declare -gA TOOL_DESC=()          # One-line description
declare -gA TOOL_PORT=()          # Default port
declare -gA TOOL_PORT_KEY=()      # localai.conf key holding the port (or host:port)
declare -gA TOOL_ENV=()           # Generated env file, relative to container home
declare -gA TOOL_PATHS=()         # Everything the tool owns in the container home
declare -gA TOOL_DATA=()          # User data inside TOOL_PATHS: kept by uninstall
declare -gA TOOL_PACKAGES=()      # Ubuntu packages the tool needs in the container
declare -gA TOOL_VENV=()          # Virtual environment (enables rollback)
declare -gA TOOL_REPO=()          # Git checkout rolled back with the venv
declare -gA TOOL_PROC=()          # Regex matching the service command line
declare -gA TOOL_SYSTEM=()        # 1 = also installs files outside the home
declare -gA TOOL_SKIP_CURRENT=()  # 1 = skip update when version equals latest

# Podman looks for GPU descriptions (CDI) in system directories only. Add the
# user's own directory so none of this needs root (read by Podman 5.2 and newer).
readonly CDI_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/cdi"
_setup_podman_config() {
    [[ -z "${CONTAINERS_CONF_OVERRIDE:-}" ]] && command -v nvidia-smi &>/dev/null || return 0
    local conf="${HOME}/.local/share/localai/containers.conf"
    if [[ ! -f "${conf}" ]] || ! grep -qF "\"${CDI_DIR}\"" "${conf}"; then
        mkdir -p "$(dirname "${conf}")"
        printf '# Written by localai.sh\n[engine]\ncdi_spec_dirs = ["/etc/cdi", "/var/run/cdi", "%s"]\n' "${CDI_DIR}" > "${conf}"
    fi
    export CONTAINERS_CONF_OVERRIDE="${conf}"
}
_setup_podman_config

# PID file path helper (inside the container's home so host can read it)
pid_file() {
    local container="$1" tool="$2"
    echo "${BASE_DIR}/${container}/.run/${tool}.pid"
}

# Log configuration
if [[ -w "${SCRIPT_DIR:-.}" ]]; then
    readonly LOG_DIR="${SCRIPT_DIR:-.}/log"
else
    readonly LOG_DIR="${HOME}/.local/share/localai/log"
fi

# Service logs are written from inside the container, so they live in its home
# directory. log/<container> links there.
service_log_file() { echo "${BASE_DIR}/$1/.logs/${2,,}.log"; }

ensure_service_log_dir() {
    local dir="${BASE_DIR}/$1/.logs" link="${LOG_DIR}/$1" f
    mkdir -p "${dir}"
    [[ -L "${link}" ]] && return 0
    if [[ -d "${link}" ]]; then
        # Logs written by older versions
        for f in "${link}"/*; do
            [[ -f "${f}" && ! -e "${dir}/${f##*/}" ]] && mv "${f}" "${dir}/"
        done
        rmdir "${link}" 2>/dev/null || return 0
    fi
    ln -s "${dir}" "${link}" 2>/dev/null || true
}

get_log_file() {
    echo "${LOG_DIR}/localai_$(date '+%Y-%m-%d').jsonl"
}

init_logging() {
    mkdir -p "${LOG_DIR}" 2>/dev/null || return 0
}

_json_escape() {
    local str="$1"
    if require_cmd jq; then
        printf '%s' "$str" | jq -Rsa '.' | sed 's/^"//;s/"$//'
        return 0   # a bare "return" inside an EXIT trap would return the script's own exit code
    fi
    str="${str//\\/\\\\}"
    str="${str//\"/\\\"}"
    str="${str//$'\n'/\\n}"
    str="${str//$'\t'/\\t}"
    str="${str//$'\r'/\\r}"
    str="${str//$'\b'/\\b}"
    str="${str//$'\f'/\\f}"
    echo "$str"
}

log_to_file() {
    local level="$1"; shift
    local ts; ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    local msg; msg="$(_json_escape "$*")"
    local log_f; log_f="$(get_log_file)"
    printf '{"timestamp":"%s","level":"%s","message":"%s"}\n' "$ts" "$level" "$msg" >> "$log_f" 2>/dev/null || return 0
}

# Run logging initialization once on load
init_logging

# ------------------------------------------------------------------------------
# COLOUR & LOGGING HELPERS
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    readonly RED=$'\033[0;31m'
    readonly GREEN=$'\033[0;32m'
    readonly YELLOW=$'\033[1;33m'
    readonly CYAN=$'\033[0;36m'
    readonly BOLD=$'\033[1m'
    readonly DIM=$'\033[2m'
    readonly RESET=$'\033[0m'
else
    readonly RED=''
    readonly GREEN=''
    readonly YELLOW=''
    readonly CYAN=''
    readonly BOLD=''
    readonly DIM=''
    readonly RESET=''
fi

log_info()    { log_to_file "INFO" "$*"; printf "${CYAN}[INFO]${RESET}    %s\n"    "$*"; }
log_success() { log_to_file "SUCCESS" "$*"; printf "${GREEN}[SUCCESS]${RESET} %s\n"   "$*"; }
log_warn()    { log_to_file "WARN" "$*"; printf "${YELLOW}[WARN]${RESET}    %s\n"  "$*"; }
_LAST_ERROR=""
log_error()   { _LAST_ERROR="$*"; log_to_file "ERROR" "$*"; printf "${RED}[ERROR]${RESET}   %s\n"     "$*" >&2; }
log_debug()   { if [[ "${LOCALAI_VERBOSE:-0}" == "1" ]]; then log_to_file "DEBUG" "$*"; printf "${DIM}[DEBUG]   %s${RESET}\n" "$*"; fi; }
# Plain (un-numbered) action line — used by nested helpers (start/stop/etc.)
log_action()  { log_to_file "STEP" "$*"; printf "${BOLD}${CYAN} ──▶${RESET} %s\n"  "$*"; }
log_header()  {
    log_to_file "HEADER" "$*"
    printf "\n${BOLD}${CYAN}%s${RESET}\n" "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    printf "${BOLD}  %s${RESET}\n"         "$*"
    printf "${BOLD}${CYAN}%s${RESET}\n\n"  "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ------------------------------------------------------------------------------
# PROGRESS HELPERS (numbered steps, timers, spinner)
# ------------------------------------------------------------------------------
# Human readable duration: 75 -> "1m 15s"
format_duration() {
    local s="${1:-0}"
    if (( s >= 3600 )); then
        printf '%dh %02dm %02ds' $(( s / 3600 )) $(( (s % 3600) / 60 )) $(( s % 60 ))
    elif (( s >= 60 )); then
        printf '%dm %02ds' $(( s / 60 )) $(( s % 60 ))
    else
        printf '%ds' "${s}"
    fi
}

_STEP_TOTAL=0
_STEP_NO=0
_STEP_ACTIVE=0
_STEP_START=0
_STEP_LABEL=""
_OP_START=0

# Begin a numbered multi-step operation: steps_begin <total_steps>
steps_begin() {
    _STEP_TOTAL="${1:-0}"
    _STEP_NO=0
    _STEP_ACTIVE=0
    _STEP_LABEL=""
    _OP_START=${SECONDS}
}

# Close the currently running step (prints its duration)
_step_close() {
    if (( _STEP_ACTIVE == 1 )); then
        local el=$(( SECONDS - _STEP_START ))
        printf "     ${GREEN}✓${RESET} ${DIM}Step %d/%d completed in %s${RESET}\n\n" \
            "${_STEP_NO}" "${_STEP_TOTAL}" "$(format_duration "${el}")"
        log_to_file "STEP_DONE" "[${_STEP_NO}/${_STEP_TOTAL}] ${_STEP_LABEL} (${el}s)"
        _STEP_ACTIVE=0
    fi
}

# Finish the numbered operation (closes the last step)
steps_end() {
    _step_close
    _STEP_TOTAL=0
    _STEP_NO=0
    _STEP_LABEL=""
}

# Numbered + timed step when inside steps_begin/steps_end, plain arrow otherwise
log_step() {
    if (( _STEP_TOTAL > 0 )); then
        _step_close
        _STEP_NO=$(( _STEP_NO + 1 ))
        (( _STEP_NO > _STEP_TOTAL )) && _STEP_TOTAL=${_STEP_NO}
        _STEP_LABEL="$*"
        _STEP_START=${SECONDS}
        _STEP_ACTIVE=1
        log_to_file "STEP" "[${_STEP_NO}/${_STEP_TOTAL}] $*"
        printf "${BOLD}${CYAN} ──▶ [%d/%d]${RESET} ${BOLD}%s${RESET}  ${DIM}(started %s)${RESET}\n" \
            "${_STEP_NO}" "${_STEP_TOTAL}" "$*" "$(date '+%H:%M:%S')"
    else
        log_action "$*"
    fi
}

# Called from EXIT/INT traps: tells the user exactly which step failed/was interrupted
report_active_step() {
    local reason="${1:-failed}"
    (( _STEP_ACTIVE == 1 )) || return 0
    local el=$(( SECONDS - _STEP_START ))
    printf "\n${RED}${BOLD} ✗ Step %d/%d %s:${RESET} %s ${DIM}(after %s)${RESET}\n" \
        "${_STEP_NO}" "${_STEP_TOTAL}" "${reason}" "${_STEP_LABEL}" "$(format_duration "${el}")" >&2
    if [[ "${reason}" == "failed" ]]; then
        printf "   ${DIM}Scroll up to see the command output that caused the error.${RESET}\n" >&2
        printf "   ${DIM}Re-running the same command is safe; completed work is reused.${RESET}\n" >&2
    fi
    log_to_file "STEP_FAILED" "[${_STEP_NO}/${_STEP_TOTAL}] ${_STEP_LABEL} ${reason} after ${el}s"
    _STEP_ACTIVE=0
}

# Run a (normally silent) host command with a live spinner + elapsed timer.
# Usage: run_with_spinner "Removing files" rm -rf /path
run_with_spinner() {
    local msg="$1"; shift
    if [[ ! -t 1 ]]; then
        log_action "${msg}..."
        "$@"
        return $?
    fi
    "$@" &
    local pid=$! start=${SECONDS} i=0 rc=0
    local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    while kill -0 "${pid}" 2>/dev/null; do
        printf "\r ${CYAN}%s${RESET} %s ${DIM}(%s)${RESET}\033[K" \
            "${frames:$(( i % 10 )):1}" "${msg}" "$(format_duration $(( SECONDS - start )))"
        i=$(( i + 1 ))
        sleep 0.2
    done
    wait "${pid}" || rc=$?
    printf "\r\033[K"
    if (( rc == 0 )); then
        printf " ${GREEN}✓${RESET} %s ${DIM}(%s)${RESET}\n" "${msg}" "$(format_duration $(( SECONDS - start )))"
    else
        printf " ${RED}✗${RESET} %s ${DIM}(failed, exit code %d)${RESET}\n" "${msg}" "${rc}"
    fi
    log_to_file "SPINNER" "${msg} rc=${rc}"
    return "${rc}"
}

die() {
    log_error "$*"
    exit 1
}

# ------------------------------------------------------------------------------
# PREREQUISITE & SYSTEM HELPERS
# ------------------------------------------------------------------------------
require_cmd() {
    local cmd="$1"
    command -v "$cmd" &>/dev/null
}

is_port_in_use() {
    local port="$1"
    if require_cmd ss; then
        ss -tlnH "sport = :${port}" 2>/dev/null | grep -q "${port}"
    elif require_cmd netstat; then
        netstat -tlnp 2>/dev/null | grep -q ":${port} "
    else
        (echo > "/dev/tcp/127.0.0.1/${port}") 2>/dev/null
    fi
}

_podman_names() { podman ps -a "$@" --format '{{.Names}}' 2>/dev/null || true; }

get_all_containers() { _podman_names --filter label=localai.managed=true; }

check_container_exists() { podman container exists "$1" 2>/dev/null; }

is_managed_container() {
    [[ "$(podman inspect -f '{{index .Config.Labels "localai.managed"}}' "$1" 2>/dev/null || true)" == "true" ]]
}

# Containers made by older versions with Distrobox: home is ~/.local/containers/<name>
is_legacy_container() {
    local home_dir="${BASE_DIR}/$1" info real
    [[ -n "$1" && -d "${home_dir}" ]] || return 1
    info="$(podman inspect -f '{{index .Config.Labels "manager"}}{{println}}{{range .Mounts}}{{println .Source}}{{end}}{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null)" || return 1
    grep -Fxq "distrobox" <<< "${info}" || return 1
    real="$(realpath "${home_dir}" 2>/dev/null || echo "${home_dir}")"
    grep -Fxq -e "${home_dir}" -e "${real}" -e "HOME=${home_dir}" -e "HOME=${real}" <<< "${info}"
}

get_legacy_containers() {
    local name
    for name in $(_podman_names); do
        if is_legacy_container "${name}"; then echo "${name}"; fi
    done
}

hint_legacy_containers() {
    local name
    for name in $(get_legacy_containers); do
        log_warn "'${name}' still uses Distrobox. Convert it (data is kept) with: localai.sh container migrate ${name}"
    done
}

ensure_container_running() {
    local container="$1"
    container_running "${container}" && return 0
    log_debug "Starting container '${container}'..." >&2
    # The GPU description must match the current driver, so refresh it first
    if [[ "$(podman inspect -f '{{index .Config.Labels "localai.gpu"}}' "${container}" 2>/dev/null || true)" == "true" ]]; then
        ensure_nvidia_host_ready >&2
    fi
    if ! podman start "${container}" >/dev/null; then
        log_error "Container '${container}' could not be started."
        return 1
    fi
}

# container_exec [--root] <container> <command...>
# Runs a command as the host user (or container root), starting the container if needed.
container_exec() {
    local -a flags=(--user "$(id -u):$(id -g)")
    if [[ "$1" == "--root" ]]; then flags=(--user 0:0 --env HOME=/root); shift; fi
    local container="$1"; shift
    ensure_container_running "${container}" || return 1
    [[ -t 0 && -t 1 ]] && flags+=(--interactive --tty --env "TERM=${TERM:-xterm}")
    podman exec "${flags[@]}" "${container}" "$@"
}

container_running() {
    [[ "$(podman inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

assert_container_exists() {
    local name="$1"
    require_cmd podman || die "podman not found. Run: localai.sh doctor"
    check_container_exists "${name}" || die "Container '${name}' not found. Create it first: localai.sh container new ${name}"
    is_managed_container "${name}" && return 0
    is_legacy_container "${name}" && die "'${name}' still uses Distrobox. Convert it (data is kept) with: localai.sh container migrate ${name}"
    die "Container '${name}' was not created by localai.sh, so it will not be touched."
}

# Launches from the application menu have no terminal: show desktop messages instead
# and keep the output in log/open.log
_FROM_MENU=0
detect_menu_launch() {
    [[ -t 0 || -t 1 || -t 2 ]] && return 0
    [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] || return 0
    _FROM_MENU=1
    exec > "${LOG_DIR}/open.log" 2>&1
}

notify_desktop() {
    [[ "${_FROM_MENU}" == 1 ]] && command -v notify-send &>/dev/null || return 0
    notify-send --app-name=LocalAI LocalAI "$1" >/dev/null 2>&1 || true
}

# Yes/no question. Anything but a clear answer is asked again; no input means no.
confirm() {
    local answer="" junk
    if [[ -t 0 ]]; then
        # Drop input that arrived before the question (e.g. the rest of a pasted
        # block of commands), which would otherwise become part of the answer
        while read -r -s -n 1000 -t 0.1 junk; do :; done
    fi
    while :; do
        printf "${YELLOW}%s [y/N]: ${RESET}" "$1"
        read -r answer || return 1
        case "${answer,,}" in
            y|yes) return 0 ;;
            ""|n|no) return 1 ;;
        esac
        printf "Please answer y or n.\n"
    done
}

container_has_gpu() {
    container_exec "$1" bash -c "command -v nvidia-smi && nvidia-smi -L" &>/dev/null
}

ensure_nvidia_host_ready() {
    require_cmd nvidia-smi || return 0

    # 1. Wake up GPU and initialize /dev/nvidia-uvm without root via setuid nvidia-modprobe
    if ! nvidia-smi >/dev/null 2>&1; then
        log_warn "nvidia-smi failed on host. If you recently updated your kernel or NVIDIA drivers, please reboot your system."
        return 0
    fi
    if [[ ! -e /dev/nvidia-uvm ]] && require_cmd nvidia-modprobe; then
        nvidia-modprobe -u -c=0 2>/dev/null || true
    fi
    if [[ ! -e /dev/nvidia-uvm ]]; then
        log_warn "Host /dev/nvidia-uvm device is missing (possible kernel/driver version mismatch after system update). A system reboot may be required for CUDA."
    fi

    # 2. Describe the GPU for Podman (CDI). Regenerated on every start because it
    #    lists driver files by version. Written aside first so a failure cannot
    #    leave a broken file.
    if require_cmd nvidia-ctk; then
        local tmp="${CDI_DIR%/*}/.localai-nvidia-cdi.yaml"
        mkdir -p "${CDI_DIR}" 2>/dev/null || true
        if nvidia-ctk cdi generate --format=yaml --output="${tmp}" >/dev/null 2>&1 && [[ -s "${tmp}" ]]; then
            mv "${tmp}" "${CDI_DIR}/nvidia.yaml"
        else
            rm -f "${tmp}"
        fi
    fi
}

ensure_base_packages() {
    local container="$1"
    shift
    local -a pkgs=("$@")
    (( ${#pkgs[@]} == 0 )) && return 0
    container_exec "${container}" bash -c "
        set -e
        # Names provided by an installed package count too (libglib2.0-0 is libglib2.0-0t64 now)
        installed=\" \$(dpkg-query -W -f='\${db:Status-Status} \${Package} \${Provides}\n' 2>/dev/null | sed -n 's/^installed //p' | tr ',\n' '  ') \"
        needed=()
        for p in ${pkgs[*]}; do
            [[ \"\$installed\" == *\" \$p \"* ]] || needed+=(\"\$p\")
        done
        if (( \${#needed[@]} == 0 )); then
            echo '     All ${#pkgs[@]} required system packages are already installed (skipping apt).'
            exit 0
        fi
        echo \"     Missing packages (\${#needed[@]}): \${needed[*]}\"
        echo '     Refreshing package index (apt-get update)...'
        sudo apt-get update -q -o Acquire::Languages=none
        echo \"     Downloading and installing \${#needed[@]} package(s)...\"
        # sudo drops exported variables, so set it on the other side
        sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q \"\${needed[@]}\"
    "
}

# Shell helpers that run INSIDE the container (native Python venv creation;
# PyTorch install with automatic GPU/CPU selection).
# Usage:  container_exec c bash -c "${CONTAINER_HELPERS}
#             ensure_python_venv <venv_dir>
#             pip_install_torch torch torchvision ..."
readonly CONTAINER_HELPERS='
ensure_python_venv() {
    local venv_dir="$1"
    if "${venv_dir}/bin/python" -m pip --version &>/dev/null; then
        echo "     Python virtual environment already present at ${venv_dir} (skipping)."
        return 0
    fi
    # --clear: an interrupted or outdated environment cannot be repaired in place
    echo "     Creating Python virtual environment at ${venv_dir}..."
    python3 -m venv --clear "${venv_dir}"
    echo "     Virtual environment created."
}
pip_install_pkg() {
    if [[ "${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}" == "1" ]]; then
        pip install --ignore-requires-python "$@"
    else
        pip install "$@" || {
            echo "     [!] Standard pip install failed (possible Requires-Python version cap); retrying with --ignore-requires-python..."
            pip install --ignore-requires-python "$@"
        }
    fi
}
pip_install_torch() {
    # $@ = packages, e.g. torch torchvision torchaudio
    if command -v nvidia-smi &>/dev/null && nvidia-smi -L &>/dev/null; then
        echo "     NVIDIA GPU detected — installing latest CUDA PyTorch (~2.5 GB download, please wait)..."
        pip_install_pkg "$@"
    else
        echo "     No NVIDIA GPU detected — installing CPU-only PyTorch (~200 MB)..."
        pip_install_pkg "$@" --index-url https://download.pytorch.org/whl/cpu
    fi
}
'
