#!/usr/bin/env bash
# ==============================================================================
#  bin/service.sh — Service Control Helpers & Tool Auto-Discovery
# ==============================================================================

set -euo pipefail

_pid_ident_file() { echo "${BASE_DIR}/$1/.run/$2.id"; }

_clear_pid_files() { rm -f "$(pid_file "$1" "$2")" "$(_pid_ident_file "$1" "$2")"; }

# Our containers have their own PID namespace; older Distrobox ones share the host's
_read_proc() {
    local container="$1" pid="$2" entry="$3"
    if [[ "$(podman inspect -f '{{.HostConfig.PidMode}}' "${container}" 2>/dev/null || true)" == "private" ]]; then
        podman exec "${container}" cat "/proc/${pid}/${entry}" 2>/dev/null
    else
        cat "/proc/${pid}/${entry}" 2>/dev/null
    fi
}

# "<boot id> <process start time>": unlike a bare PID this is never reused
_process_ident() {
    local stat rest; local -a f
    stat="$(_read_proc "$1" "$2" stat)" || return 1
    rest="${stat##*) }"
    read -ra f <<< "${rest}"
    [[ "${f[0]:-Z}" == "Z" || "${f[0]}" == "X" ]] && return 1
    echo "$(cat /proc/sys/kernel/random/boot_id) ${f[19]}"
}

# Prints the PID of a tool's service only if that process is really ours.
service_pid() {
    local container="$1" tool="${2,,}" pid_f ident_f pid ident
    pid_f="$(pid_file "${container}" "${tool}")"
    ident_f="$(_pid_ident_file "${container}" "${tool}")"
    [[ -f "${pid_f}" ]] || return 1
    pid="$(cat "${pid_f}" 2>/dev/null || true)"
    [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
    ident="$(_process_ident "${container}" "${pid}")" || return 1
    if [[ -f "${ident_f}" ]]; then
        [[ "$(cat "${ident_f}")" == "${ident}" ]] || return 1
    else
        # PID file from an older version: must be from this boot and look like the tool
        local btime written cmdline
        btime="$(awk '/^btime/ {print $2}' /proc/stat)"
        written="$(stat -c %Y "${pid_f}")"
        (( written >= btime )) || return 1
        cmdline="$(_read_proc "${container}" "${pid}" cmdline | tr '\0' ' ')" || return 1
        [[ "${cmdline}" =~ ${TOOL_PROC[${tool}]:-${tool}} ]] || return 1
    fi
    echo "${pid}"
}

rotate_log_file() {
    local log_f="$1"
    local max_size="${2:-10485760}" # 10MB
    local max_backups="${3:-3}"
    [[ ! -f "${log_f}" ]] && return 0
    local size; size="$(stat -c%s "${log_f}" 2>/dev/null || echo 0)"
    (( size < max_size )) && return 0
    for (( i = max_backups; i >= 1; i-- )); do
        local prev=$(( i - 1 ))
        if (( prev == 0 )); then
            [[ -f "${log_f}" ]] && mv "${log_f}" "${log_f}.1"
        else
            [[ -f "${log_f}.${prev}" ]] && mv "${log_f}.${prev}" "${log_f}.${i}"
        fi
    done
    rm -f "${log_f}.$((max_backups + 1))" 2>/dev/null || true
}

start_service_in_container() {
    local container="$1"
    local tool_name="$2"
    local target_port="$3"
    local expected_comm="$4"
    local start_script="$5"
    local timeout="${6:-15}"
    local health_url="${7:-http://localhost:${target_port}}"

    assert_container_exists "${container}"

    local home_dir="${BASE_DIR}/${container}"
    local pid_f; pid_f="$(pid_file "${container}" "${tool_name,,}")"
    local log_f; log_f="$(service_log_file "${container}" "${tool_name}")"

    mkdir -p "${home_dir}/.run"
    ensure_service_log_dir "${container}"
    ensure_container_running "${container}" || return 1
    rotate_log_file "${log_f}"

    local running_pid
    if running_pid="$(service_pid "${container}" "${tool_name}")"; then
        log_warn "${tool_name} is already running (PID ${running_pid}) in '${container}'."
        return 0
    fi
    _clear_pid_files "${container}" "${tool_name,,}"

    if [[ -n "${target_port}" ]] && is_port_in_use "${target_port}"; then
        log_error "Port ${target_port} is already in use on host!"
        log_info  "${tool_name} or another service appears to be running on port ${target_port}."
        return 1
    fi

    log_action "Starting ${tool_name} in '${container}' (background)..."
    # Detached: the service keeps running after this script and terminal are gone
    if ! podman exec -d --user "$(id -u):$(id -g)" --workdir "${home_dir}" "${container}" bash -c "${start_script}" >/dev/null; then
        log_error "${tool_name} could not be started in '${container}'."
        return 1
    fi

    local pid=""
    for (( i = 1; i <= 20; i++ )); do
        if [[ -f "${pid_f}" ]]; then
            pid="$(cat "${pid_f}" 2>/dev/null || echo "")"
            [[ -n "${pid}" && "${pid}" =~ ^[0-9]+$ ]] && break
        fi
        sleep 0.25
    done

    if [[ -n "${pid}" ]]; then
        local ident_f; ident_f="$(_pid_ident_file "${container}" "${tool_name,,}")"
        _process_ident "${container}" "${pid}" > "${ident_f}" || rm -f "${ident_f}"
        log_info "Process launched (PID ${pid}). Logs: ${log_f}"
        if [[ -n "${target_port}" ]]; then
            local wrc=0
            wait_for_service "${health_url}" "${timeout}" "${tool_name}" "${pid}" "${log_f}" "${container}" || wrc=$?
            if (( wrc == 2 )); then
                log_error "${tool_name} exited during startup. Last log lines:"
                _show_log_tail "${log_f}" 20
                rm -f "${pid_f}"
                return 1
            elif (( wrc == 1 )); then
                log_warn "${tool_name} is running (PID ${pid}) but not responding yet — it may still be loading."
                log_info "Follow progress: localai.sh logs ${container}:${tool_name,,}"
                log_info "Check later    : localai.sh status ${container}:${tool_name,,}"
                return 0
            fi
            log_success "${tool_name} started (PID ${pid}). Access: ${health_url}"
        else
            log_success "${tool_name} started (PID ${pid})."
        fi
        return 0
    fi

    log_error "${tool_name} failed to start or stopped immediately. Last log lines:"
    _show_log_tail "${log_f}" 20
    rm -f "${pid_f}"
    return 1
}

# Print last N lines of a log file, indented & dimmed
_show_log_tail() {
    local log_f="$1" n="${2:-20}"
    if [[ -s "${log_f}" ]]; then
        printf "${DIM}%s${RESET}\n" "────────── ${log_f} (last ${n} lines) ──────────" >&2
        tail -n "${n}" "${log_f}" | while IFS= read -r l; do printf "${DIM}  │${RESET} %s\n" "${l}" >&2; done
        printf "${DIM}%s${RESET}\n" "──────────────────────────────────────────────" >&2
    else
        log_info "(log file is empty or missing: ${log_f})"
    fi
}

_signal_service() {
    local container="$1" pid="$2" sig="$3"
    podman exec --user "$(id -u):$(id -g)" "${container}" \
        bash -c "pkill -${sig} -P '${pid}'; kill -${sig} '${pid}'" >/dev/null 2>&1 || true
}

stop_service_in_container() {
    local container="$1"
    local tool_name="$2"
    local timeout="${3:-10}"
    local pid_f; pid_f="$(pid_file "${container}" "${tool_name}")"

    if [[ ! -f "${pid_f}" ]]; then
        log_info "${tool_name} is not running in '${container}'."
        return 0
    fi

    local pid
    if ! pid="$(service_pid "${container}" "${tool_name}")"; then
        log_info "${tool_name} is not running in '${container}' (removed a stale PID file)."
        _clear_pid_files "${container}" "${tool_name}"
        return 0
    fi

    log_action "Stopping ${tool_name} (PID ${pid}) in '${container}' (graceful timeout: ${timeout}s)..."
    log_to_file "SERVICE_STOP" "Initiating stop sequence for ${tool_name} (PID ${pid}) in container '${container}'"

    _signal_service "${container}" "${pid}" TERM
    local i
    for (( i = 0; i < timeout * 2; i++ )); do
        service_pid "${container}" "${tool_name}" >/dev/null || break
        sleep 0.5
    done
    if service_pid "${container}" "${tool_name}" >/dev/null; then
        log_info "Graceful timeout reached — sending SIGKILL..."
        _signal_service "${container}" "${pid}" KILL
        sleep 1
    fi

    stty sane 2>/dev/null || true
    if service_pid "${container}" "${tool_name}" >/dev/null; then
        log_error "Failed to stop ${tool_name} (PID ${pid}) in '${container}'."
        return 1
    fi
    _clear_pid_files "${container}" "${tool_name}"
    log_success "${tool_name} stopped."
    log_to_file "SERVICE_STOPPED" "${tool_name} in '${container}' stopped successfully."
    if declare -f post_stop_cleanup >/dev/null 2>&1; then
        post_stop_cleanup "${container}" "${tool_name}"
    fi
}

status_service_in_container() {
    local container="$1" tool_name="$2" st
    log_header "Status: ${tool_name} in container '${container}'"
    st="$(get_tool_status_in_container "${container}" "${tool_name}")"
    case "${st}" in
        running*)   log_success "${tool_name} is ${st}." ;;
        incomplete) log_warn "${tool_name} is only partly installed. Repair it with: localai.sh install ${container}:${tool_name}" ;;
        *)          log_info "${tool_name} is ${st}." ;;
    esac
}

# Are the tool's files in place? (says nothing about whether the install finished)
is_tool_present() {
    local container="$1" tool="${2,,}"
    local hook="is_installed_${tool}"
    if declare -f "${hook}" >/dev/null 2>&1; then
        "${hook}" "${container}"
        return $?
    fi
    local home_dir="${BASE_DIR}/${container}"
    [[ -d "${home_dir}/.${tool}" || -d "${home_dir}/${tool}" || -f "${home_dir}/.${tool}.env" ]]
}

# Echoes: running (PID n) | stopped | incomplete | not installed
get_tool_status_in_container() {
    local container="$1" tool="$2" pid
    if pid="$(service_pid "${container}" "${tool}")"; then
        echo "running (PID ${pid})"
        return 0
    fi
    case "$(tool_install_state "${container}" "${tool}")" in
        installed)  echo "stopped" ;;
        incomplete) echo "incomplete" ;;
        *)          echo "not installed" ;;
    esac
}

# Port of a tool: the running service's own setting, otherwise localai.conf
tool_port() {
    local container="$1" tool="$2" env_f settings="" conf val
    env_f="${BASE_DIR}/${container}/${TOOL_ENV[${tool}]:-.${tool}.user.env}"
    if [[ -f "${env_f}" ]] && service_pid "${container}" "${tool}" >/dev/null; then
        settings="$(cat "${env_f}")"
    else
        conf="$(resolve_config_file "${container}")" || conf=""
        settings="$(extract_tool_config "${conf}" "${tool}")"
    fi
    val="$(awk -F'"' -v k="export ${TOOL_PORT_KEY[${tool}]:-PORT}=" 'index($0, k) == 1 { v = $2 } END { print v }' <<< "${settings}")"
    val="${val##*:}"
    if [[ "${val}" =~ ^[0-9]+$ ]]; then echo "${val}"; else echo "${TOOL_PORT[${tool}]:-}"; fi
}

status_all_containers_tree() {
    log_header "LocalAI Managed Status"

    local container_list; container_list="$(get_all_containers)"
    local containers=()
    if [[ -n "${container_list}" ]]; then
        while IFS= read -r c; do
            [[ -n "$c" ]] && containers+=("$c")
        done <<< "${container_list}"
    fi

    hint_legacy_containers
    if [[ ${#containers[@]} -eq 0 ]]; then
        log_info "No containers found."
        return 0
    fi

    local tools=()
    local t
    for t in $(get_supported_tools); do
        [[ -n "$t" ]] && tools+=("$t")
    done

    printf "${BOLD}status${RESET}\n"

    local num_containers=${#containers[@]}
    local c_idx=0

    for container in "${containers[@]}"; do
        c_idx=$((c_idx + 1))
        local c_prefix="├── "
        local c_sub_prefix="│   "
        if (( c_idx == num_containers )); then
            c_prefix="└── "
            c_sub_prefix="    "
        fi

        printf "%s${BOLD}${CYAN}%s${RESET}\n" "${c_prefix}" "${container}"

        local installed_tools=()
        for tool in "${tools[@]}"; do
            if [[ "$(get_tool_status_in_container "${container}" "${tool}")" != "not installed" ]]; then
                installed_tools+=("${tool}")
            fi
        done

        local num_installed=${#installed_tools[@]}
        if (( num_installed == 0 )); then
            printf "%s└── ${DIM}(no tools installed)${RESET}\n" "${c_sub_prefix}"
            continue
        fi

        local t_idx=0
        for tool in "${installed_tools[@]}"; do
            t_idx=$((t_idx + 1))
            local t_prefix="├── "
            if (( t_idx == num_installed )); then
                t_prefix="└── "
            fi

            local st; st="$(get_tool_status_in_container "${container}" "${tool}")"
            local st_color="${DIM}"
            if [[ "${st}" == running* ]]; then
                st_color="${GREEN}"
            elif [[ "${st}" == "incomplete" ]]; then
                st_color="${RED}"
            elif [[ "${st}" == "stopped" ]]; then
                st_color="${YELLOW}"
            fi

            printf "%s%s%-15s ${st_color}%s${RESET}\n" "${c_sub_prefix}" "${t_prefix}" "${tool}" "[${st}]"
        done
    done
    printf "\n"
}

# wait_for_service <url> [timeout] [name] [pid] [log_file] [container]
# Returns: 0 = ready, 1 = timed out (process still alive), 2 = process died
wait_for_service() {
    local url="$1" timeout="${2:-30}" name="${3:-service}"
    local pid="${4:-}" log_f="${5:-}" container="${6:-}"
    log_action "Waiting for ${name} to become ready at ${url} (timeout ${timeout}s)..."

    local start=${SECONDS} i=0 last_report=0 elapsed=0
    local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    local is_tty=0; [[ -t 1 ]] && is_tty=1
    local cols; cols="$(tput cols 2>/dev/null || echo 100)"
    local max_log=$(( cols - 40 )); (( max_log < 20 )) && max_log=20

    while :; do
        elapsed=$(( SECONDS - start ))
        if curl -sf -m 2 "${url}" > /dev/null 2>&1; then
            (( is_tty )) && printf "\r\033[K"
            log_success "${name} is online and responding at ${url} (after $(format_duration "${elapsed}"))"
            log_to_file "HEALTH_CHECK" "${name} responds OK at ${url}"
            return 0
        fi

        # Early crash detection
        if [[ -n "${pid}" && -n "${container}" ]] && ! service_pid "${container}" "${name}" >/dev/null; then
            (( is_tty )) && printf "\r\033[K"
            log_to_file "HEALTH_CHECK_DIED" "${name} (PID ${pid}) exited after ${elapsed}s"
            return 2
        fi

        if (( elapsed >= timeout )); then
            break
        fi

        local last=""
        if [[ -n "${log_f}" && -s "${log_f}" ]]; then
            last="$(tail -n 1 "${log_f}" 2>/dev/null | tr '\r' '\n' | grep -v '^[[:space:]]*$' | tail -n 1 | tr -d '\033' | cut -c1-"${max_log}")" || last=""
        fi
        if (( is_tty )); then
            printf "\r ${CYAN}%s${RESET} Waiting for %s ${DIM}(%ss / %ss)${RESET} ${DIM}%s${RESET}\033[K" \
                "${frames:$(( i % 10 )):1}" "${name}" "${elapsed}" "${timeout}" "${last}"
        elif (( elapsed - last_report >= 10 )); then
            printf "     ...still waiting for %s (%ss / %ss) %s\n" "${name}" "${elapsed}" "${timeout}" "${last}"
            last_report=${elapsed}
        fi
        i=$(( i + 1 ))
        sleep 0.5
    done

    (( is_tty )) && printf "\r\033[K"
    log_warn "${name} did not respond at ${url} within ${timeout} seconds."
    log_to_file "HEALTH_CHECK_TIMEOUT" "${name} timed out after ${timeout}s at ${url}"
    return 1
}

# Auto-discover tools placed in bin/tools/
get_supported_tools() {
    local tools=()
    local tool_dir="${SCRIPT_DIR}/bin/tools"
    if [[ -d "${tool_dir}" ]]; then
        local sh_files
        sh_files=("${tool_dir}"/*.sh)
        for f in "${sh_files[@]}"; do
            if [[ -f "$f" ]]; then
                local bname
                bname="$(basename "$f" .sh)"
                tools+=("$bname")
            fi
        done
    fi
    echo "${tools[*]:-}"
}

tool_is_supported() {
    local tool="$1"
    local t
    local supported_tools; supported_tools="$(get_supported_tools)"
    for t in ${supported_tools}; do
        [[ "$t" == "$tool" ]] && return 0
    done
    return 1
}
