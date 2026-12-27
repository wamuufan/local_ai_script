#!/usr/bin/env bash
# ==============================================================================
#  localai.sh — Local AI Environment Manager
#  Version : 0.1.0-beta
#  Author  : wamuufan
#  License : BSD 2-Clause
#
#  Manages isolated, modular AI development & runtime environments
#  using Podman.
#
#  USAGE:
#    localai.sh container new <name>
#    localai.sh container list
#    localai.sh container rm <name>
#    localai.sh install <container>:<tool>
#    localai.sh uninstall [--purge] <container>:<tool>
#    localai.sh list | outdated
#    localai.sh start   <container>:<tool>
#    localai.sh stop    <container>:<tool>
#    localai.sh status  <container>:<tool>
#    localai.sh logs    <container>:<tool>
#    localai.sh shell   <container>
#    localai.sh doctor
# ==============================================================================

set -euo pipefail
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

# Find script directory reliably, also when called through a symlink
SCRIPT_DIR="$(cd "$(dirname "$(realpath "$0" 2>/dev/null || readlink -f "$0" 2>/dev/null || echo "$0")")" && pwd)"

# Source core components
source "${SCRIPT_DIR}/bin/common.sh"
source "${SCRIPT_DIR}/bin/config.sh"
source "${SCRIPT_DIR}/bin/service.sh"
source "${SCRIPT_DIR}/bin/container.sh"
source "${SCRIPT_DIR}/bin/doctor.sh"
source "${SCRIPT_DIR}/bin/memory.sh"
source "${SCRIPT_DIR}/bin/state.sh"
source "${SCRIPT_DIR}/bin/package.sh"

# Source all tool modules automatically
if [[ -d "${SCRIPT_DIR}/bin/tools" ]]; then
    for tool_script in "${SCRIPT_DIR}/bin/tools"/*.sh; do
        [[ -f "${tool_script}" ]] && source "${tool_script}"
    done
fi

# ------------------------------------------------------------------------------
# COMMAND IMPLEMENTATIONS
# ------------------------------------------------------------------------------

_validate_tool_name() {
    local tool="$1"
    if [[ ! "${tool}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        log_error "Invalid tool name format: '${tool}'"
        exit 1
    fi
    local supported_tools; supported_tools="$(get_supported_tools)"
    local found=false
    local t
    for t in ${supported_tools}; do
        if [[ "$t" == "$tool" ]]; then
            found=true
            break
        fi
    done
    if [[ "${found}" != "true" ]]; then
        log_error "Unknown tool: '${tool}'"
        log_info  "Supported tools: ${supported_tools}"
        exit 1
    fi
}

_ACTIVE_LOCK_DIRS=()

_acquire_container_lock() {
    local container="$1"
    local lock_dir="${BASE_DIR}/${container}/.container.lock.d"
    mkdir -p "${BASE_DIR}/${container}"
    # A lock whose owner is gone (crash, power loss) is stale
    local owner; owner="$(cat "${lock_dir}/pid" 2>/dev/null || true)"
    if [[ -n "${owner}" && ! -d "/proc/${owner}" ]]; then
        rm -f "${lock_dir}/pid"
        rmdir "${lock_dir}" 2>/dev/null || true
    fi
    if ! mkdir "${lock_dir}" 2>/dev/null; then
        die "Another install or uninstall operation is currently running on container '${container}'. If stale, remove: ${lock_dir}"
    fi
    echo "$$" > "${lock_dir}/pid"
    _ACTIVE_LOCK_DIRS+=("${lock_dir}")
}

_release_container_lock() {
    local container="$1"
    local lock_dir="${BASE_DIR}/${container}/.container.lock.d"
    rm -f "${lock_dir}/pid"
    rmdir "${lock_dir}" 2>/dev/null || true
}

_release_all_locks() {
    for ld in "${_ACTIVE_LOCK_DIRS[@]:-}"; do
        # A lock we already released may belong to another localai.sh by now
        [[ "$(cat "${ld}/pid" 2>/dev/null || true)" == "$$" ]] || continue
        rm -f "${ld}/pid"
        rmdir "${ld}" 2>/dev/null || true
    done
    _ACTIVE_LOCK_DIRS=()
}

_on_interrupt() {
    log_warn "Operation interrupted by user! Cleaning up..."
    report_active_step "interrupted"
    stty sane 2>/dev/null || true
    exit 130
}

_on_exit() {
    local rc=$?
    # Clean-up must run to the end, whatever failed before it
    set +e
    if (( rc != 0 )); then
        notify_desktop "Could not be opened. ${_LAST_ERROR:-} Details: ${LOG_DIR}/open.log"
    fi
    (( rc != 0 && rc != 130 )) && report_active_step "failed"
    _pending_abort || true
    _release_all_locks
    stty sane 2>/dev/null || true
}

trap '_on_exit' EXIT
trap '_on_interrupt' INT TERM

_validate_target_args() {
    local usage_msg="$1"
    shift
    [[ $# -eq 0 ]] && die "${usage_msg}"

    for arg in "$@"; do
        if [[ "${arg}" != *":"* ]]; then
            die "Invalid target format: '${arg}'. Expected format: <container>:<tool1,tool2,...>"
        fi
        local container="${arg%%:*}"
        local tools="${arg#*:}"
        if [[ "${tools}" == *":"* ]]; then
            die "Invalid target format: '${arg}'. Only one colon separator is allowed."
        fi
        [[ -z "${container}" || -z "${tools}" ]] && die "Invalid target format: '${arg}'. Both container and tool(s) must be specified."

        assert_container_exists "${container}"

        IFS=',' read -ra tool_array <<< "${tools}"
        for tool in "${tool_array[@]}"; do
            tool="${tool// /}"
            [[ -z "${tool}" ]] && continue
            if [[ "${tool}" == "all" ]]; then
                continue
            fi
            _validate_tool_name "${tool}"
        done
    done
}

_expand_container_tools() {
    local container="$1"
    local tools_csv="$2"
    local mode="${3:-service}"

    local -a raw_tools=()
    local has_all=false
    IFS=',' read -ra raw_tools <<< "${tools_csv}"

    local -a result=()
    for t in "${raw_tools[@]}"; do
        t="${t// /}"
        [[ -z "$t" ]] && continue
        if [[ "$t" == "all" ]]; then
            has_all=true
        else
            result+=("$t")
        fi
    done

    if [[ "${has_all}" == "true" ]]; then
        local supported_tools; supported_tools="$(get_supported_tools)"
        local found_any=false
        for t in ${supported_tools}; do
            if [[ "${mode}" != "all" && "$t" == "viewer" ]]; then
                continue
            fi
            local st; st="$(tool_install_state "${container}" "$t")"
            # Installs that did not finish can only be stopped, inspected or removed
            if [[ "${st}" == "installed" || ( "${mode}" == "any" && "${st}" == "incomplete" ) ]]; then
                found_any=true
                result+=("$t")
            fi
        done
        if [[ "${found_any}" == "false" ]]; then
            log_warn "No installed tools found in '${container}'." >&2
        fi
    fi

    local -a unique=()
    for t in "${result[@]}"; do
        local already=false
        for u in "${unique[@]:-}"; do
            if [[ "$u" == "$t" ]]; then
                already=true
                break
            fi
        done
        if [[ "${already}" == "false" ]]; then
            unique+=("$t")
        fi
    done

    echo "${unique[*]:-}"
}

cmd_install() {
    local usage="Usage: localai.sh install [--with-mlx] [--no-install-comfyui-manager] [--ignore-requires-python] <container>:<tool1,tool2,...> [<container2>:<tool3,...> ...]"
    export LOCALAI_NO_COMFYUI_MANAGER=0 LOCALAI_IGNORE_REQUIRES_PYTHON=0 LOCALAI_WITH_MLX=0
    local -a targets=()
    local arg tool
    for arg in "$@"; do
        case "${arg}" in
            --with-mlx) LOCALAI_WITH_MLX=1 ;;
            --no-install-comfyui-manager|--no-manager) LOCALAI_NO_COMFYUI_MANAGER=1 ;;
            --ignore-requires-python) LOCALAI_IGNORE_REQUIRES_PYTHON=1 ;;
            -*) die "Unknown option for install: ${arg}" ;;
            *)  targets+=("${arg}") ;;
        esac
    done
    _validate_target_args "${usage}" ${targets[@]+"${targets[@]}"}
    if [[ "${LOCALAI_WITH_MLX}" == 1 && ! " ${targets[*]//[:,]/ } " == *" ollama "* ]]; then
        die "--with-mlx only applies to ollama, e.g.: localai.sh install --with-mlx llm:ollama"
    fi
    # Checked up front so that nothing is installed before the command is refused
    for arg in "${targets[@]}"; do
        tool="${arg#*:}"
        [[ ",${tool// /}," == *",all,"* ]] && die "'all' target is not supported for install. Please specify explicit tool names."
    done

    for arg in "${targets[@]}"; do
        local container="${arg%%:*}"
        local -a tool_array=()
        IFS=',' read -ra tool_array <<< "${arg#*:}"
        _acquire_container_lock "${container}"
        for tool in "${tool_array[@]}"; do
            tool="${tool// /}"
            [[ -z "${tool}" ]] && continue
            run_install "${container}" "${tool}"
        done
        _release_container_lock "${container}"
    done
}

# Tools an uninstall target refers to; with --purge, "all" also covers tools that
# were uninstalled earlier but whose data is still there.
_uninstall_tools() {
    local container="$1" tools_csv="$2" purge="$3" t
    if [[ ",${tools_csv// /}," != *",all,"* ]]; then
        _expand_container_tools "${container}" "${tools_csv}" all
        return 0
    fi
    for t in $(get_supported_tools); do
        if [[ "$(tool_install_state "${container}" "${t}")" != "absent" ]] \
            || { (( purge == 1 )) && [[ -n "$(tool_all_paths "${container}" "${t}")" ]]; }; then
            echo "${t}"
        fi
    done
}

cmd_uninstall() {
    local usage="Usage: localai.sh uninstall [--purge [-y]] <container>:<tool1,tool2,...|all> [<container2>:<tool3,...> ...]"
    local purge=0 yes=0 arg tool p
    local -a targets=()
    for arg in "$@"; do
        case "${arg}" in
            --purge|-p) purge=1 ;;
            -y|--yes)   yes=1 ;;
            -*) die "Unknown option for uninstall: ${arg}" ;;
            *)  targets+=("${arg}") ;;
        esac
    done
    _validate_target_args "${usage}" ${targets[@]+"${targets[@]}"}

    if (( purge == 1 )); then
        log_warn "--purge PERMANENTLY DELETES these, including models, chats and generated files:"
        for arg in "${targets[@]}"; do
            local container="${arg%%:*}"
            for tool in $(_uninstall_tools "${container}" "${arg#*:}" 1); do
                for p in $(tool_all_paths "${container}" "${tool}"); do
                    printf "    %-8s %s\n" "$(path_size "${container}" "${p}")" "${BASE_DIR}/${container}/${p}"
                done
            done
        done
        if (( yes == 0 )); then
            confirm "Delete them?" || { log_info "Aborted. Nothing was deleted."; return 0; }
        fi
    fi

    for arg in "${targets[@]}"; do
        local container="${arg%%:*}"
        _acquire_container_lock "${container}"
        for tool in $(_uninstall_tools "${container}" "${arg#*:}" "${purge}"); do
            if [[ "${tool}" != "viewer" ]]; then
                "stop_${tool}" "${container}" || die "${tool} is still running, so it was not uninstalled."
            fi
            "uninstall_${tool}" "${container}"
            if (( purge == 1 )); then purge_tool_files "${container}" "${tool}"; fi
            state_clear "${container}" "${tool}"
            remove_desktop_entries "${container}" "${tool}"
            for p in $(tool_data_paths "${container}" "${tool}"); do
                log_info "Kept your data: ${BASE_DIR}/${container}/${p} ($(path_size "${container}" "${p}"))"
            done
        done
        _release_container_lock "${container}"
    done
}

cmd_update() {
    local usage="Usage: localai.sh update [--force] [--ignore-requires-python] <container>:<tool1,tool2,...|all> [<container2>:<tool3,...> ...]"
    export LOCALAI_IGNORE_REQUIRES_PYTHON=0 LOCALAI_FORCE_UPDATE=0
    local -a targets=()
    local arg tool
    for arg in "$@"; do
        case "${arg}" in
            --ignore-requires-python) LOCALAI_IGNORE_REQUIRES_PYTHON=1 ;;
            --force) LOCALAI_FORCE_UPDATE=1 ;;
            -*) die "Unknown option for update: ${arg}" ;;
            *)  targets+=("${arg}") ;;
        esac
    done
    _validate_target_args "${usage}" ${targets[@]+"${targets[@]}"}

    for arg in "${targets[@]}"; do
        local container="${arg%%:*}"
        _acquire_container_lock "${container}"
        local expanded_tools; expanded_tools="$(_expand_container_tools "${container}" "${arg#*:}")"
        for tool in ${expanded_tools}; do
            run_update "${container}" "${tool}"
        done
        _release_container_lock "${container}"
    done
}

cmd_start() {
    _validate_target_args "Usage: localai.sh start <container>:<tool1,tool2,...> [<container2>:<tool3,...> ...]" "$@"

    for arg in "$@"; do
        local container="${arg%%:*}"
        local tools="${arg#*:}"

        local expanded_tools; expanded_tools="$(_expand_container_tools "${container}" "${tools}")"
        for tool in ${expanded_tools}; do
            [[ -z "${tool}" ]] && continue
            run_start "${container}" "${tool}"
        done
    done
}

cmd_stop() {
    _validate_target_args "Usage: localai.sh stop <container>:<tool1,tool2,...> [<container2>:<tool3,...> ...]" "$@"

    for arg in "$@"; do
        local container="${arg%%:*}"
        local tools="${arg#*:}"

        local expanded_tools; expanded_tools="$(_expand_container_tools "${container}" "${tools}" any)"
        for tool in ${expanded_tools}; do
            [[ -z "${tool}" ]] && continue
            "stop_${tool}" "${container}"
        done
    done
    stty sane 2>/dev/null || true
}

cmd_status() {
    if [[ $# -eq 0 ]]; then
        status_all_containers_tree
        return 0
    fi

    _validate_target_args "Usage: localai.sh status [<container>:<tool1,tool2,...> ...]" "$@"

    for arg in "$@"; do
        local container="${arg%%:*}"
        local tools="${arg#*:}"

        local expanded_tools; expanded_tools="$(_expand_container_tools "${container}" "${tools}" any)"
        for tool in ${expanded_tools}; do
            [[ -z "${tool}" ]] && continue
            status_service_in_container "${container}" "${tool}"
        done
    done
}

cmd_logs() {
    local lines=100
    local follow=true

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--lines)
                if [[ ! "${2:-}" =~ ^[1-9][0-9]*$ ]]; then
                    die "Option '$1' requires a positive integer argument."
                fi
                lines="$2"
                shift 2
                ;;
            --no-follow|--no-tail)
                follow=false
                shift
                ;;
            --)
                shift
                break
                ;;
            -*)
                die "Unknown logs option: $1"
                ;;
            *)
                break
                ;;
        esac
    done

    _validate_target_args "Usage: localai.sh logs [-n <lines>] [--no-follow] <container>:<tool1,tool2,...> [<container2>:<tool3,...> ...]" "$@"

    local -a log_files=()

    for arg in "$@"; do
        local container="${arg%%:*}"
        local tools="${arg#*:}"

        local -a expanded_tools=($(_expand_container_tools "${container}" "${tools}" any))
        for tool in "${expanded_tools[@]}"; do
            [[ -z "${tool}" ]] && continue

            local log_file; log_file="$(service_log_file "${container}" "${tool}")"
            if [[ ! -f "${log_file}" ]]; then
                if [[ "${#expanded_tools[@]}" -gt 1 ]]; then
                    log_warn "No log file found for ${tool} in ${container} (skipping)."
                    continue
                fi
                log_error "No log file found for ${tool} in '${container}' (${log_file})."
                log_info  "Please start the service first using: localai.sh start ${container}:${tool}"
                exit 1
            fi
            log_files+=("${log_file}")
        done
    done

    if [[ ${#log_files[@]} -eq 0 ]]; then
        die "No log files found to display."
    fi

    if [[ "${follow}" == "true" ]]; then
        log_info "Following runtime logs... (showing last ${lines} lines, Press Ctrl+C to stop)"
        tail -n "${lines}" -f "${log_files[@]}"
    else
        log_info "Showing last ${lines} lines of runtime logs..."
        tail -n "${lines}" "${log_files[@]}"
    fi
}

cmd_restart() {
    _validate_target_args "Usage: localai.sh restart <container>:<tool1,tool2,...> [<container2>:<tool3,...> ...]" "$@"

    for arg in "$@"; do
        local container="${arg%%:*}"
        local tools="${arg#*:}"

        local expanded_tools; expanded_tools="$(_expand_container_tools "${container}" "${tools}")"
        for tool in ${expanded_tools}; do
            [[ -z "${tool}" ]] && continue
            log_info "Restarting ${tool} in '${container}'..."
            "stop_${tool}" "${container}"
            sleep 1
            run_start "${container}" "${tool}"
        done
    done
}

cmd_shell() {
    local container="${1:-}"
    [[ -z "${container}" ]] && die "Usage: localai.sh shell <container>"
    assert_container_exists "${container}"
    log_info "Entering '${container}' — type 'exit' to return to host."
    container_exec "${container}" bash -l
}

cmd_model() {
    local action="${1:-}"
    case "${action}" in
        pull)
            local target="${2:-}"
            local model_name="${3:-}"
            [[ -z "${target}" || "${target}" != *":"* ]] && die "Usage: localai.sh model pull <container>:<tool> <model_name>"
            [[ -z "${model_name}" ]] && die "Model name required."

            local container="${target%%:*}"
            local tool="${target#*:}"
            assert_container_exists "${container}"
            _validate_tool_name "${tool}"

            local hook="pull_model_${tool}"
            if declare -f "${hook}" >/dev/null 2>&1; then
                "${hook}" "${container}" "${model_name}"
            else
                die "Tool '${tool}' does not support standalone model pulling via this script."
            fi
            ;;
        list)
            local target="${2:-}"
            [[ -z "${target}" || "${target}" != *":"* ]] && die "Usage: localai.sh model list <container>:<tool>"

            local container="${target%%:*}"
            local tool="${target#*:}"
            assert_container_exists "${container}"
            _validate_tool_name "${tool}"

            local hook="list_models_${tool}"
            if declare -f "${hook}" >/dev/null 2>&1; then
                "${hook}" "${container}"
            else
                die "Tool '${tool}' does not support model listing via this script."
            fi
            ;;
        *)
            die "Usage: localai.sh model {pull|list} <container>:<tool> [model_name]"
            ;;
    esac
}

cmd_transcribe() {
    local target="${1:-}"
    local file="${2:-}"
    [[ -z "${target}" || -z "${file}" ]] && die "Usage: localai.sh transcribe <container>:whisper <audio_file> [args...]"

    local container="${target%%:*}"
    local tool="${target#*:}"
    [[ "${tool}" != "whisper" ]] && die "Transcribe command is only for the whisper tool."
    assert_container_exists "${container}"

    if [[ ! -f "${file}" ]]; then
        die "Audio file not found: ${file}"
    fi

    local hook="transcribe_${tool}"
    if declare -f "${hook}" >/dev/null 2>&1; then
        "${hook}" "${container}" "${file}" "${@:3}"
    else
        die "Transcribe hook not found for tool '${tool}'"
    fi
}

cmd_open() {
    detect_menu_launch
    local target="${1:-}"
    local extra_arg="${2:-}"

    if [[ -z "${target}" ]]; then
        die "Usage: localai.sh open <container>:<tool>  (e.g., localai.sh open vision:comfyui)"
    fi

    local container=""
    local tool=""
    local url=""
    local title=""

    if [[ "${target}" == *":"* ]]; then
        container="${target%%:*}"
        tool="${target#*:}"
    elif [[ -n "${extra_arg}" ]]; then
        container="${target}"
        if [[ "${extra_arg}" =~ ^[0-9]+$ ]]; then
            url="http://localhost:${extra_arg}"
            title="LocalAI (${extra_arg})"
        elif [[ "${extra_arg}" =~ ^https?:// ]]; then
            url="${extra_arg}"
            title="LocalAI (${extra_arg})"
        else
            tool="${extra_arg}"
        fi
    else
        die "Invalid target format: '${target}'. Expected <container>:<tool> or <container> <port|url>"
    fi

    assert_container_exists "${container}"

    if [[ -n "${tool}" ]]; then
        _validate_tool_name "${tool}"
        [[ -n "${TOOL_PORT[${tool}]:-}" ]] || die "'${tool}' has no page to open."

        # Auto-start service if it is stopped
        if ! service_pid "${container}" "${tool}" >/dev/null; then
            log_info "${tool} is not running in '${container}'. Starting it first..."
            notify_desktop "Starting ${TOOL_TITLE[${tool}]:-${tool}}..."
            run_start "${container}" "${tool}"
        fi
        url="http://localhost:$(tool_port "${container}" "${tool}")"
        title="${TOOL_TITLE[${tool}]:-${tool}} - LocalAI"
    fi

    # Ensure viewer launcher is installed
    if ! is_installed_viewer "${container}"; then
        log_info "Viewer is not installed in '${container}'. Installing automatically..."
        _acquire_container_lock "${container}"
        run_install "${container}" viewer
        _release_container_lock "${container}"
    fi

    local app_id="localai-${container}-viewer"
    local icon_path=""
    if [[ -n "${tool}" ]]; then
        app_id="localai-${container}-${tool}"
        ensure_viewer_desktop_entry "${container}" "${tool}" "${title}"
        local host_icon="${HOME}/.local/share/icons/localai/${tool}.png"
        if [[ -f "${host_icon}" ]]; then
            icon_path="${host_icon}"
        fi
    fi

    log_info "Opening ${title} (${url}) in lightweight WebKitGTK window..."
    open_viewer_window "${container}" "${tool:-app}" "${url}" "${title}" "${app_id}" "${icon_path}"
}


_help_tool_list() {
    local t port
    for t in $(get_supported_tools); do
        port="${TOOL_PORT[${t}]:-}"
        printf "        ${CYAN}• %-10s${RESET} ${DIM}: %s%s${RESET}\n" "${t}" "${TOOL_DESC[${t}]:-}" "${port:+  [Port: ${port}]}"
    done
}

cmd_help() {
    cat <<EOF

${BOLD}${CYAN}LocalAI Environment Manager${RESET} ${DIM}v${SCRIPT_VERSION}${RESET}

${BOLD}USAGE${RESET}
  localai.sh [${CYAN}-v${RESET} | ${CYAN}--verbose${RESET}] [${CYAN}-c${RESET} | ${CYAN}--config${RESET} <file>] <command> [arguments]
  localai.sh [${CYAN}-V${RESET} | ${CYAN}--version${RESET}]

${BOLD}CONTAINER MANAGEMENT${RESET}
  ${CYAN}container new${RESET}   <name> [--cpu-only|--no-nvidia]
      Create a new Ubuntu container with its own home directory
      at ~/.local/containers/<name>. (NVIDIA GPU passthrough auto-enabled if available)

  ${CYAN}container list${RESET}
      List all managed containers, GPU access, and disk usage.

  ${CYAN}container migrate${RESET} <name> [-y] [--cpu-only]
      Convert a container made by an older, Distrobox based version. Data is kept.

  ${CYAN}container rm${RESET}    <name> [${CYAN}-y${RESET} | ${CYAN}--yes${RESET}] [${CYAN}-p${RESET} | ${CYAN}--purge${RESET}]
      Remove a container.
      ${DIM}-y, --yes  :${RESET} Skip interactive prompt.
      ${DIM}-p, --purge:${RESET} Permanently delete container data directory as well.

  ${CYAN}shell${RESET}           <container>
      Open an interactive shell (bash) inside the specified container.

${BOLD}SERVICE & TOOL MANAGEMENT${RESET}
  ${CYAN}model pull${RESET}      <container>:<tool> <model_name>
      Download and set a model for a specific tool (e.g., whisper, ollama).

  ${CYAN}model list${RESET}      <container>:<tool>
      List downloaded or available models for a specific tool (e.g., whisper, ollama).

  ${CYAN}transcribe${RESET}      <container>:whisper <file> [--lang <lang>] [--format <format>]
      Transcribe an audio file using whisper. Output saved next to original file.

  ${CYAN}install${RESET}         [--with-mlx] [--no-install-comfyui-manager] [--ignore-requires-python] <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Install tool(s) inside container(s) (idempotent / safe to re-run).
      ${DIM}Options:${RESET}
        ${CYAN}--with-mlx${RESET}                                    : Add Ollama's engine for NVFP4 models (NVIDIA, 1.1 GB).
        ${CYAN}--no-install-comfyui-manager${RESET}, ${CYAN}--no-manager${RESET} : Skip ComfyUI-Manager installation.
        ${CYAN}--ignore-requires-python${RESET}                      : Ignore Python version constraints during pip install.
      ${DIM}Available tools:${RESET}
$(_help_tool_list)

  ${CYAN}uninstall${RESET}       [--purge [-y]] <container>:<tool1,tool2,...|all>
      Remove tool(s) but keep models, chats and generated files.
      ${DIM}--purge:${RESET} delete that data too (lists it and asks first; -y skips the question).

  ${CYAN}list${RESET}            Show installed tools with version and state.
  ${CYAN}info${RESET}            <tool> | <container>:<tool>
  ${CYAN}outdated${RESET}        Show tools that have a newer upstream version.
  ${CYAN}rollback${RESET}        [-y] <container>:<tool>
      Return to the version before the last update (Python based tools).

  ${CYAN}update${RESET}          [--force] [--ignore-requires-python] <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Update tool(s) to their latest release. A failed update of a Python based
      tool is undone automatically.
      ${DIM}Options:${RESET}
        ${CYAN}--force${RESET}                                       : Update even if the latest version is already installed.
        ${CYAN}--ignore-requires-python${RESET}                      : Ignore Python version constraints during pip install.

  ${CYAN}start${RESET}           <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Start tool(s) in background inside container(s) (PID double-start protected).

  ${CYAN}stop${RESET}            <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Gracefully stop running tool service(s) (SIGTERM → SIGKILL after timeout).

  ${CYAN}restart${RESET}         <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Restart tool service(s) inside container(s) (stop then start).

  ${CYAN}status${RESET}          [<container>:<tool1,tool2,...> ...]
      No args : Display status tree of all managed containers and installed tools.
      With args: Check service status for specified container(s) and tool(s).

  ${CYAN}logs${RESET}            [${CYAN}-n${RESET} <lines>] [${CYAN}--no-follow${RESET}] <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
      Tail live runtime logs for tool(s) inside container(s).

  ${CYAN}open${RESET}            <container>:<tool>
      Open tool UI in an ultra-lightweight, distraction-free WebKitGTK window (~45MB RAM).
      (Auto-starts tool if stopped, auto-installs viewer if missing).

${BOLD}CONFIGURATION & MEMORY MANAGEMENT${RESET}
  ${CYAN}config${RESET} [show|profile <name>]
      Show active localai.conf status or switch global memory profile
      (${DIM}aggressive, balanced, performance${RESET}).

  ${CYAN}memory status${RESET} [<container>]
      Display host RAM, Swap, NVIDIA GPU VRAM, and AI process memory usage.

  ${CYAN}memory clean${RESET}  [<container>] [${CYAN}--all${RESET}|${CYAN}--vram${RESET}|${CYAN}--ram${RESET}|${CYAN}--cache${RESET}]
      Reclaim VRAM (evict resident models), purge shared memory, and sync caches.

${BOLD}SYSTEM COMMANDS${RESET}
  ${CYAN}doctor${RESET}
      Check host system for core (podman, git, etc.) and optional dependencies.

  ${CYAN}version${RESET}, ${CYAN}-V${RESET}, ${CYAN}--version${RESET}
      Display script version.

  ${CYAN}help${RESET}, ${CYAN}-h${RESET}, ${CYAN}--help${RESET}
      Show this help message.

${BOLD}LOGGING ARCHITECTURE${RESET}
  ${DIM}System Logs :${RESET} ${LOG_DIR}/localai_YYYY-MM-DD.jsonl (daily JSONL format)
  ${DIM}Tool Logs   :${RESET} ${LOG_DIR}/<container>/<tool>.log

EOF
}

# ------------------------------------------------------------------------------
# MAIN DISPATCHER
# ------------------------------------------------------------------------------
main() {
    if [[ $# -eq 0 ]]; then
        log_info "Use '${CYAN}-h${RESET}' or '${CYAN}--help${RESET}' for usage information."
        exit 1
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -V|--version|version)
                echo "localai.sh v${SCRIPT_VERSION}"
                exit 0
                ;;
            -h|--help|help)
                cmd_help
                exit 0
                ;;
            -v|--verbose)
                export LOCALAI_VERBOSE=1
                shift
                ;;
            -c|--config)
                if [[ $# -lt 2 || -z "${2:-}" || ! -f "${2:-}" ]]; then
                    die "Configuration file not found: ${2:-}"
                fi
                export LOCALAI_CONFIG="$2"
                shift 2
                ;;
            -*)
                die "Unknown global option: $1"
                ;;
            *)
                break
                ;;
        esac
    done

    if [[ $# -eq 0 ]]; then
        log_info "Use '${CYAN}-h${RESET}' or '${CYAN}--help${RESET}' for usage information."
        exit 1
    fi

    if [[ -n "${LOCALAI_CONFIG:-}" && ! -f "${LOCALAI_CONFIG}" ]]; then
        log_warn "LOCALAI_CONFIG points to a missing file, so it is ignored: ${LOCALAI_CONFIG}" >&2
    fi

    local cmd="${1}"
    shift || true

    case "${cmd}" in
        container)
            local sub="${1:-}"
            shift || true
            case "${sub}" in
                new)    cmd_container_new  "$@" ;;
                list)   cmd_container_list      ;;
                rm)     cmd_container_rm    "$@" ;;
                migrate) cmd_container_migrate "$@" ;;
                *)
                    log_error "Unknown container sub-command: '${sub}'"
                    log_info  "Usage: localai.sh container {new|list|rm|migrate} [args]"
                    exit 1
                    ;;
            esac
            ;;
        install)    cmd_install    "$@" ;;
        uninstall)  cmd_uninstall  "$@" ;;
        update)     cmd_update     "$@" ;;
        list|ls)    cmd_list            ;;
        info)       cmd_info       "$@" ;;
        outdated)   cmd_outdated        ;;
        rollback)   cmd_rollback   "$@" ;;
        start)      cmd_start      "$@" ;;
        stop)       cmd_stop       "$@" ;;
        restart)    cmd_restart    "$@" ;;
        status)     cmd_status     "$@" ;;
        logs)       cmd_logs       "$@" ;;
        open)       cmd_open       "$@" ;;
        shell)      cmd_shell      "$@" ;;
        model)      cmd_model      "$@" ;;
        transcribe) cmd_transcribe "$@" ;;
        doctor)     cmd_doctor          ;;
        config)     cmd_config     "$@" ;;
        memory)     cmd_memory     "$@" ;;
        version|-V|--version) echo "localai.sh v${SCRIPT_VERSION}" ;;
        help|-h|--help) cmd_help        ;;
        *)
            log_error "Unknown command: '${cmd}'"
            log_info  "Use '${CYAN}-h${RESET}' or '${CYAN}--help${RESET}' for usage information."
            exit 1
            ;;
    esac
}

main "$@"
