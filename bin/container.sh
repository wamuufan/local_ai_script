#!/usr/bin/env bash
# ==============================================================================
#  bin/container.sh — Podman Container Management Commands
# ==============================================================================

set -euo pipefail

# Creates (does not start) a container. Only its own home directory is shared with
# the host; the network is shared so services stay reachable on localhost.
_podman_create() {
    local name="$1" gpu="$2" home_dir="${BASE_DIR}/$1" tz=""
    local -a args=(
        --name "${name}"
        --label localai.managed=true
        --label "localai.gpu=${gpu}"
        --userns keep-id
        --user root
        --network host
        --shm-size 2g
        --pids-limit -1
        --cap-add AUDIT_WRITE
        --security-opt label=disable
        --volume "${home_dir}:${home_dir}"
        --workdir "${home_dir}"
        --env "HOME=${home_dir}"
        --env "USER=$(id -un)"
        --env LANG=C.UTF-8
        --env "PATH=${home_dir}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    )
    tz="$(readlink -f /etc/localtime 2>/dev/null || true)"
    [[ "${tz}" == */zoneinfo/* ]] && args+=(--env "TZ=${tz##*/zoneinfo/}")
    [[ "${gpu}" == "true" ]] && args+=(--device nvidia.com/gpu=all)

    # PID 1 only keeps the container alive and reaps finished background processes
    podman create "${args[@]}" "${BASE_IMAGE}" \
        bash -c 'trap "exit 0" TERM INT; while :; do sleep 86400 & wait $!; done' >/dev/null
}

# Gives the host user a matching account with passwordless sudo inside the
# container (container root is an unprivileged user on the host), then installs
# the base packages.
_container_bootstrap() {
    local name="$1"
    container_exec --root "${name}" bash -c '
        set -e
        name="$1" uid="$2" gid="$3" home="$4"
        export DEBIAN_FRONTEND=noninteractive
        if old="$(getent group "$gid" | cut -d: -f1)" && [[ -n "$old" ]]; then
            [[ "$old" == "$name" ]] || groupmod -n "$name" "$old"
        else
            groupadd -g "$gid" "$name"
        fi
        if old="$(getent passwd "$uid" | cut -d: -f1)" && [[ -n "$old" ]]; then
            [[ "$old" == "$name" ]] || usermod -l "$name" "$old"
            usermod -d "$home" -g "$gid" -s /bin/bash "$name"
        else
            useradd -M -u "$uid" -g "$gid" -d "$home" -s /bin/bash "$name"
        fi
        apt-get update -q -o Acquire::Languages=none
        apt-get upgrade -y -q
        apt-get install -y -q sudo tzdata \
            python3 python3-pip python3-venv python3-dev \
            git curl wget ca-certificates \
            zstd lz4 pigz tar gzip unzip xz-utils \
            libgl1 libglib2.0-0 ffmpeg \
            procps pciutils jq libzstd-dev \
            build-essential \
            libtcmalloc-minimal4
        echo "#$uid ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/localai
        chmod 440 /etc/sudoers.d/localai
    ' _ "$(id -un)" "$(id -u)" "$(id -g)" "${BASE_DIR}/${name}"
}

_ensure_base_image() {
    podman image exists "${BASE_IMAGE}" 2>/dev/null && return 0
    log_info "Pulling container image ${BASE_IMAGE}..."
    podman pull "${BASE_IMAGE}" \
        || die "Failed to pull base image '${BASE_IMAGE}'. Please check your internet connection or registry availability."
}

# Fails with instructions before anything is created if the GPU cannot be passed in
_check_gpu_passthrough() {
    require_cmd nvidia-ctk \
        || die "nvidia-ctk not found. Install the 'nvidia-container-toolkit' package, or use --cpu-only."
    ensure_nvidia_host_ready
    local out
    if out="$(podman run --rm --network none --security-opt label=disable --device nvidia.com/gpu=all "${BASE_IMAGE}" nvidia-smi -L 2>&1)"; then
        log_info "GPU reachable from containers: ${out%%$'\n'*}"
        return 0
    fi
    log_error "The GPU could not be passed to a test container:"
    printf '%s\n' "${out}" | tail -n 5 | sed 's/^/    /' >&2
    log_info "Podman older than 5.2 only reads the system-wide GPU description. Create it with:"
    log_info "  sudo mkdir -p /etc/cdi && sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml"
    die "Fix this and retry, or use --cpu-only."
}

# ------------------------------------------------------------------------------
# COMMAND: container new
# ------------------------------------------------------------------------------
cmd_container_new() {
    local usage="Usage: localai.sh container new <name> [--cpu-only|--no-nvidia]"
    local name="" gpu=true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cpu-only|--no-nvidia) gpu=false ;;
            -*) die "Unknown option '$1' for container new" ;;
            *)  [[ -z "${name}" ]] || die "Unexpected argument '$1'"; name="$1" ;;
        esac
        shift
    done
    [[ -z "${name}" ]] && die "${usage}"
    [[ "${name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "Invalid container name: '${name}' (use letters, digits, '_', '.', '-')"
    require_cmd podman || die "podman not found. Run: localai.sh doctor"
    require_cmd nvidia-smi || gpu=false

    log_header "Creating container: ${name}"

    if check_container_exists "${name}"; then
        if is_legacy_container "${name}"; then
            die "'${name}' is an older Distrobox container. Convert it with: localai.sh container migrate ${name}"
        fi
        is_managed_container "${name}" || die "A container named '${name}' already exists but was not created by localai.sh. Pick another name."
        log_warn "Container '${name}' already exists. Skipping creation."
        return 0
    fi

    steps_begin 3
    log_step "Checking base image and GPU access..."
    _ensure_base_image
    [[ "${gpu}" == "true" ]] && _check_gpu_passthrough

    log_step "Creating container..."
    mkdir -p "${BASE_DIR}/${name}"
    _pending_begin create "${name}" ""
    _podman_create "${name}" "${gpu}"

    log_step "Installing base packages..."
    _container_bootstrap "${name}"
    _PENDING_OP=""

    # The home directory may hold tools from an earlier container of this name.
    # Their system packages were lost with it.
    local tool
    local -a reinstall=()
    for tool in $(get_supported_tools); do
        case "$(tool_install_state "${name}" "${tool}")" in
            installed)
                # shellcheck disable=SC2086
                ensure_base_packages "${name}" ${TOOL_PACKAGES[${tool}]:-} \
                    || log_warn "Some packages of ${tool} are missing. Repair it with: localai.sh install ${name}:${tool}"
                ;;
            incomplete) reinstall+=("${tool}") ;;
        esac
    done
    steps_end

    for tool in "${reinstall[@]}"; do
        log_warn "${tool} has to be installed again (its data is kept): localai.sh install ${name}:${tool}"
    done
    log_success "Container '${name}' is ready."
    log_info    "Home directory : ${BASE_DIR}/${name}"
    log_info    "Enter shell    : localai.sh shell ${name}"
    log_info    "Install a tool : localai.sh install ${name}:<tool>"
}

# ------------------------------------------------------------------------------
# COMMAND: container migrate (Distrobox → Podman)
# ------------------------------------------------------------------------------
# The home directory (models, chats, virtual environments) is reused as it is.
# Only what lives outside it is installed again. The old container is renamed and
# kept until the user removes it; any failure puts it back.
cmd_container_migrate() {
    local name="" gpu=true yes=0 tool p
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cpu-only|--no-nvidia) gpu=false ;;
            -y|--yes) yes=1 ;;
            -*) die "Unknown option '$1' for container migrate" ;;
            *)  [[ -z "${name}" ]] || die "Unexpected argument '$1'"; name="$1" ;;
        esac
        shift
    done
    [[ -z "${name}" ]] && die "Usage: localai.sh container migrate <name> [-y] [--cpu-only]"
    check_container_exists "${name}" || die "Container '${name}' not found."
    if is_managed_container "${name}"; then
        log_success "'${name}' already uses Podman directly. Nothing to do."
        return 0
    fi
    is_legacy_container "${name}" || die "Container '${name}' was not created by localai.sh, so it will not be touched."
    local old="${name}-distrobox-old"
    check_container_exists "${old}" && die "'${old}' already exists. Remove it first: podman rm -f ${old}"
    require_cmd nvidia-smi || gpu=false

    log_header "Migrating '${name}' from Distrobox to Podman"
    local -a tools=()
    for tool in $(get_supported_tools); do
        [[ "$(tool_install_state "${name}" "${tool}")" == "installed" ]] && tools+=("${tool}")
    done
    log_info "Installed tools : ${tools[*]:-none}"
    log_info "Your data in ${BASE_DIR}/${name} stays where it is."
    log_info "The old container is kept as '${old}' until you delete it."
    # Distrobox shared the whole home directory of the user; the new container does not
    for tool in ${tools[@]+"${tools[@]}"}; do warn_outside_links "${name}" "${tool}"; done
    if (( yes == 0 )); then
        confirm "Stop its services and migrate?" || { log_info "Aborted."; return 0; }
    fi

    _acquire_container_lock "${name}"
    steps_begin 5
    log_step "Checking base image and GPU access (nothing is changed yet)..."
    _ensure_base_image
    [[ "${gpu}" == "true" ]] && _check_gpu_passthrough

    log_step "Stopping the old container..."
    mkdir -p "${BASE_DIR}/${name}/.localai"
    local pkg_list="${BASE_DIR}/${name}/.localai/distrobox-packages.txt"
    if container_running "${name}"; then
        for p in "${BASE_DIR}/${name}/.run"/*.pid; do
            [[ -f "${p}" ]] || continue
            stop_service_in_container "${name}" "$(basename "${p}" .pid)" 15 \
                || die "A service could not be stopped, so nothing was migrated."
        done
        podman exec "${name}" apt-mark showmanual > "${pkg_list}" 2>/dev/null || rm -f "${pkg_list}"
        podman stop -t 10 "${name}" >/dev/null
    fi

    log_step "Creating the new container..."
    _pending_begin migrate "${name}" "${old}"
    podman rename "${name}" "${old}"
    _podman_create "${name}" "${gpu}"

    log_step "Installing base packages..."
    _container_bootstrap "${name}"

    log_step "Restoring installed tools..."
    for tool in ${tools[@]+"${tools[@]}"}; do
        log_info "${tool}..."
        if [[ -n "${TOOL_SYSTEM[${tool}]:-}" || "${tool}" == "viewer" ]]; then
            LOCALAI_REPAIR=1 "install_${tool}" "${name}"
        else
            # shellcheck disable=SC2086
            ensure_base_packages "${name}" ${TOOL_PACKAGES[${tool}]:-}
            if [[ -n "${TOOL_VENV[${tool}]:-}" ]] \
                && ! container_exec "${name}" "${BASE_DIR}/${name}/${TOOL_VENV[${tool}]}/bin/python" -m pip --version >/dev/null; then
                log_warn "${tool}: its Python environment does not work in the new container. Repair it with: localai.sh install ${name}:${tool}"
                state_set "${name}" "${tool}" "status=failed"
                continue
            fi
        fi
        _state_mark_installed "${name}" "${tool}"
    done
    steps_end
    _PENDING_OP=""
    _release_container_lock "${name}"

    if [[ -s "${pkg_list}" ]]; then
        local missing
        missing="$(container_exec "${name}" apt-mark showmanual | sort | comm -13 - <(sort "${pkg_list}") | tr '\n' ' ')" || missing=""
        [[ -n "${missing}" ]] && log_info "Packages that were only in the old container (most came with Distrobox): ${missing}"
    fi
    log_success "'${name}' now runs on Podman alone."
    log_info "Try your tools first. Then free the disk space of the old container: podman rm ${old}"
}

# ------------------------------------------------------------------------------
# COMMAND: container list
# ------------------------------------------------------------------------------
cmd_container_list() {
    log_header "LocalAI Containers"
    require_cmd podman || die "podman not found. Run: localai.sh doctor"

    local containers legacy
    containers="$(get_all_containers)"
    legacy="$(get_legacy_containers)"
    if [[ -z "${containers}${legacy}" ]]; then
        log_info "No containers found."
        return 0
    fi

    printf "${BOLD}%-24s %-12s %-6s %-10s %-s${RESET}\n" "NAME" "STATUS" "GPU" "SIZE" "DATA DIR"
    local name status gpu size color
    for name in ${containers} ${legacy}; do
        status="$(podman inspect -f '{{.State.Status}}' "${name}" 2>/dev/null || echo unknown)"
        gpu="$(podman inspect -f '{{index .Config.Labels "localai.gpu"}}' "${name}" 2>/dev/null || true)"
        size="$(timeout 5 du -sh "${BASE_DIR}/${name}" 2>/dev/null | awk '{print $1}')" || size="?"
        color="${DIM}"; [[ "${status}" == "running" ]] && color="${GREEN}"
        [[ "${gpu}" == "true" ]] && gpu=yes || gpu=no
        if is_legacy_container "${name}"; then status="distrobox"; gpu="-"; color="${YELLOW}"; fi
        printf "${color}%-24s${RESET} %-12s %-6s %-10s %-s\n" "${name}" "${status}" "${gpu}" "${size:-?}" "${BASE_DIR}/${name}"
    done
    printf "\n${DIM}Tip: data dirs are kept by 'container rm' unless you add --purge${RESET}\n"
    hint_legacy_containers
}

# Files written with sudo inside the container belong to a mapped user ID, which
# only Podman's user namespace may delete.
_delete_container_home() {
    local dir="${BASE_DIR:?}/${1:?}"
    rm -rf -- "${dir}" 2>/dev/null || podman unshare rm -rf -- "${dir}"
}

# ------------------------------------------------------------------------------
# COMMAND: container rm
# ------------------------------------------------------------------------------
cmd_container_rm() {
    local name="" force_yes=0 purge_data=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) force_yes=1 ;;
            -p|--purge) purge_data=1 ;;
            -*) die "Unknown option '$1' for container rm" ;;
            *)  [[ -z "${name}" ]] || die "Unexpected argument: '$1'"; name="$1" ;;
        esac
        shift
    done
    [[ -z "${name}" ]] && die "Usage: localai.sh container rm <name> [-y|--yes] [-p|--purge]"

    local home_dir="${BASE_DIR}/${name}"
    log_header "Removing container: ${name}"
    is_legacy_container "${name}" || assert_container_exists "${name}"

    if (( purge_data == 1 )); then
        log_warn "WARNING: --purge flag specified! This will PERMANENTLY DELETE:"
    else
        log_warn "This will REMOVE the container but KEEP all data in:"
    fi
    log_warn "  ${home_dir}"
    if (( force_yes == 0 )); then
        confirm "Proceed?" || { log_info "Aborted."; return 0; }
    fi

    _acquire_container_lock "${name}"
    if container_running "${name}"; then
        local pid_f
        for pid_f in "${home_dir}/.run"/*.pid; do
            [[ -f "${pid_f}" ]] || continue
            stop_service_in_container "${name}" "$(basename "${pid_f}" .pid)" 5 || true
        done
    fi
    stop_viewer "${name}" || true
    run_with_spinner "Removing container" podman rm -f -t 10 "${name}"
    remove_desktop_entries "${name}"
    _release_container_lock "${name}"

    if (( purge_data == 1 )); then
        # The name was validated above: it belongs to an existing container of ours
        run_with_spinner "Deleting files" _delete_container_home "${name}" \
            || die "Some files could not be deleted: ${home_dir}"
        if [[ -L "${LOG_DIR}/${name}" ]]; then rm -f "${LOG_DIR}/${name}"; fi
        log_success "Container '${name}' and data directory purged."
    else
        log_success "Container '${name}' removed."
        log_info    "Data preserved at : ${home_dir}"
        log_info    "To restore        : localai.sh container new ${name}"
    fi
}
