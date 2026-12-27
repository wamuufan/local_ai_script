#!/usr/bin/env bash
# ==============================================================================
#  bin/state.sh — Install Records, Snapshots & Rollback
# ==============================================================================
#  Every tool has a small record in <container home>/.localai/state/<tool>:
#    status       installing | updating | failed | installed
#    version      version seen after the last successful install/update
#    container_id container the tool was installed into
# ==============================================================================

set -euo pipefail

# The only place that deletes tool directories. Refuses anything that is not a
# real path strictly inside ~/.local/containers/<container>/.
remove_inside() {
    local container="$1" rel; shift
    [[ "${container}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "Refusing to delete: invalid container name '${container}'"
    for rel in "$@"; do
        if [[ -z "${rel}" || "${rel}" == /* || "${rel}" == "." || "/${rel}/" == *"/../"* || "/${rel}/" == *"/./"* ]]; then
            die "Refusing to delete unsafe path '${rel}' in '${container}'"
        fi
        rm -rf -- "${BASE_DIR:?}/${container:?}/${rel:?}"
    done
}

_state_file() { echo "${BASE_DIR}/$1/.localai/state/$2"; }

state_get() {
    local f; f="$(_state_file "$1" "$2")"
    [[ -f "${f}" ]] || return 0
    awk -v k="$3" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }' "${f}"
}

# state_set <container> <tool> key=value [key=value ...]
state_set() {
    local f; f="$(_state_file "$1" "$2")"; shift 2
    mkdir -p "$(dirname "${f}")"
    local content="" pair
    [[ -f "${f}" ]] && content="$(cat "${f}")"
    for pair in "$@"; do
        content="$(awk -v k="${pair%%=*}" '$0 != "" && index($0, k "=") != 1' <<< "${content}")"
        content+=$'\n'"${pair}"
    done
    printf '%s\n' "${content#$'\n'}" > "${f}.tmp"
    mv "${f}.tmp" "${f}"
}

state_clear() { rm -f "$(_state_file "$1" "$2")"; }

_container_id() { podman inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }

tool_version() {
    local hook="tool_version_$2"
    if declare -f "${hook}" >/dev/null 2>&1; then "${hook}" "$1" 2>/dev/null || true; fi
}

# Version of a pip package, read from the venv without entering the container
venv_package_version() {
    local container="$1" tool="$2" pkg="$3" d
    for d in "${BASE_DIR}/${container}/${TOOL_VENV[${tool}]}"/lib/python*/site-packages/"${pkg}"-*.dist-info; do
        [[ -d "${d}" ]] || continue
        d="${d##*/"${pkg}"-}"
        echo "${d%.dist-info}"
        return 0
    done
    return 1
}

# Echoes: installed | incomplete | absent
tool_install_state() {
    local container="$1" tool="$2" status present=false
    status="$(state_get "${container}" "${tool}" status)"
    case "${status}" in
        installing|updating|failed) echo "incomplete"; return 0 ;;
    esac
    if is_tool_present "${container}" "${tool}"; then present=true; fi
    if [[ "${present}" == "false" ]]; then
        if [[ "${status}" == "installed" ]]; then echo "incomplete"; else echo "absent"; fi
        return 0
    fi
    # Files outside the container home are lost when the container is re-created
    if [[ -n "${TOOL_SYSTEM[${tool}]:-}" ]]; then
        local recorded current
        recorded="$(state_get "${container}" "${tool}" container_id)"
        if [[ -n "${recorded}" ]]; then
            current="$(_container_id "${container}")"
            if [[ -n "${current}" && "${current}" != "${recorded}" ]]; then
                echo "incomplete"; return 0
            fi
        fi
    fi
    echo "installed"
}

_state_mark_installed() {
    local container="$1" tool="$2" now installed_at
    now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    installed_at="$(state_get "${container}" "${tool}" installed_at)"
    state_set "${container}" "${tool}" \
        "status=installed" \
        "version=$(tool_version "${container}" "${tool}")" \
        "container_id=$(_container_id "${container}")" \
        "installed_at=${installed_at:-${now}}" \
        "updated_at=${now}"
}

# ------------------------------------------------------------------------------
# SNAPSHOT / ROLLBACK (virtual environment, plus the git commit for ComfyUI)
# ------------------------------------------------------------------------------
_tool_repo() { if [[ -n "${TOOL_REPO[$2]:-}" ]]; then echo "${BASE_DIR}/$1/${TOOL_REPO[$2]}"; fi; }

snapshot_tool() {
    local container="$1" tool="$2" rel venv
    rel="${TOOL_VENV[${tool}]:-}"
    [[ -n "${rel}" ]] || return 0
    venv="${BASE_DIR}/${container}/${rel}"
    [[ -d "${venv}" ]] || return 0
    log_info "Saving the current version so a failed update can be undone..."
    remove_inside "${container}" "${rel}.prev" "${rel}.prev.tmp"
    # Copy-on-write clone where supported, otherwise hard links (pip replaces
    # files instead of editing them, so linked copies stay intact).
    if ! cp -a --reflink=always "${venv}" "${venv}.prev.tmp" 2>/dev/null; then
        remove_inside "${container}" "${rel}.prev.tmp"
        cp -al "${venv}" "${venv}.prev.tmp"
    fi
    mv "${venv}.prev.tmp" "${venv}.prev"
    local repo commit=""
    repo="$(_tool_repo "${container}" "${tool}")"
    [[ -n "${repo}" ]] && commit="$(git -C "${repo}" rev-parse HEAD 2>/dev/null || true)"
    state_set "${container}" "${tool}" \
        "prev_version=$(tool_version "${container}" "${tool}")" "prev_commit=${commit}"
}

can_rollback() {
    [[ -n "${TOOL_VENV[$2]:-}" && -d "${BASE_DIR}/$1/${TOOL_VENV[$2]}.prev" ]]
}

# Swaps current and previous version, so calling it twice changes nothing.
swap_with_snapshot() {
    local container="$1" tool="$2"
    can_rollback "${container}" "${tool}" || return 1
    local rel="${TOOL_VENV[${tool}]}" venv cur_version cur_commit="" repo prev_commit
    venv="${BASE_DIR}/${container}/${rel}"
    cur_version="$(tool_version "${container}" "${tool}")"
    prev_commit="$(state_get "${container}" "${tool}" prev_commit)"
    repo="$(_tool_repo "${container}" "${tool}")"
    if [[ -n "${repo}" && -n "${prev_commit}" ]]; then
        cur_commit="$(git -C "${repo}" rev-parse HEAD 2>/dev/null || true)"
        # --keep refuses rather than discarding local edits
        git -C "${repo}" reset -q --keep "${prev_commit}" || return 1
    fi
    remove_inside "${container}" "${rel}.swap"
    if [[ -d "${venv}" ]]; then mv "${venv}" "${venv}.swap"; fi
    mv "${venv}.prev" "${venv}"
    if [[ -d "${venv}.swap" ]]; then mv "${venv}.swap" "${venv}.prev"; fi
    state_set "${container}" "${tool}" "status=installed" \
        "version=$(tool_version "${container}" "${tool}")" \
        "prev_version=${cur_version}" "prev_commit=${cur_commit}"
}

_restore_after_failed_update() {
    local container="$1" tool="$2"
    if swap_with_snapshot "${container}" "${tool}"; then
        remove_inside "${container}" "${TOOL_VENV[${tool}]}.prev"
        state_set "${container}" "${tool}" "prev_version=" "prev_commit="
        log_warn "Update of ${tool} did not finish; the previous version ($(state_get "${container}" "${tool}" version)) was restored."
    else
        state_set "${container}" "${tool}" "status=failed"
        log_warn "Update of ${tool} did not finish. Repair it with: localai.sh install ${container}:${tool}"
    fi
}

# ------------------------------------------------------------------------------
# TRACKED OPERATIONS
# ------------------------------------------------------------------------------
_PENDING_OP=""
_PENDING_CONTAINER=""
_PENDING_TOOL=""

_pending_begin() { _PENDING_OP="$1"; _PENDING_CONTAINER="$2"; _PENDING_TOOL="$3"; }

# Called from the EXIT trap (also reached after Ctrl+C and failed commands)
_pending_abort() {
    local op="${_PENDING_OP}"
    _PENDING_OP=""
    case "${op}" in
        install)
            state_set "${_PENDING_CONTAINER}" "${_PENDING_TOOL}" "status=failed"
            log_warn "Install of ${_PENDING_TOOL} did not finish. Re-run: localai.sh install ${_PENDING_CONTAINER}:${_PENDING_TOOL}"
            ;;
        update) _restore_after_failed_update "${_PENDING_CONTAINER}" "${_PENDING_TOOL}" ;;
        create)
            podman rm -f -t 1 "${_PENDING_CONTAINER}" >/dev/null 2>&1 || true
            log_warn "Container '${_PENDING_CONTAINER}' was not finished and has been removed. Files in its home directory were kept."
            ;;
        migrate)
            # _PENDING_TOOL holds the old container's temporary name
            if podman container exists "${_PENDING_TOOL}"; then
                podman rm -f -t 1 "${_PENDING_CONTAINER}" >/dev/null 2>&1 || true
                podman rename "${_PENDING_TOOL}" "${_PENDING_CONTAINER}" || true
            fi
            log_warn "Migration did not finish. The old Distrobox container '${_PENDING_CONTAINER}' was put back; no data was changed."
            ;;
    esac
}

run_install() {
    local container="$1" tool="$2"
    export LOCALAI_REPAIR=0
    if [[ "$(tool_install_state "${container}" "${tool}")" == "incomplete" ]]; then LOCALAI_REPAIR=1; fi
    _pending_begin install "${container}" "${tool}"
    state_set "${container}" "${tool}" "status=installing"
    "install_${tool}" "${container}"
    _PENDING_OP=""
    _state_mark_installed "${container}" "${tool}"
}

require_installed() {
    local container="$1" tool="$2"
    case "$(tool_install_state "${container}" "${tool}")" in
        absent)     die "${tool} is not installed in '${container}'. Install it first: localai.sh install ${container}:${tool}" ;;
        incomplete) die "${tool} is only partly installed in '${container}'. Repair it first: localai.sh install ${container}:${tool}" ;;
    esac
}

run_update() {
    local container="$1" tool="$2"
    declare -f "update_${tool}" >/dev/null 2>&1 || die "Update is not supported for tool '${tool}'"

    # A crash or power loss mid-update leaves "updating" behind: undo it first
    if [[ "$(state_get "${container}" "${tool}" status)" == "updating" ]]; then
        _restore_after_failed_update "${container}" "${tool}"
    fi
    require_installed "${container}" "${tool}"

    # Skip the download when the tool can cheaply tell it is already current
    if [[ "${LOCALAI_FORCE_UPDATE:-0}" != "1" && -n "${TOOL_SKIP_CURRENT[${tool}]:-}" ]]; then
        local cur latest
        cur="$(tool_version "${container}" "${tool}")"
        latest="$(latest_revision "${tool}")"
        if [[ -n "${cur}" && "${cur}" == "${latest}" ]]; then
            log_success "${tool} is already up to date (${cur}) in '${container}'. Use --force to reinstall."
            return 0
        fi
    fi

    snapshot_tool "${container}" "${tool}"
    _pending_begin update "${container}" "${tool}"
    state_set "${container}" "${tool}" "status=updating"
    "update_${tool}" "${container}"
    _PENDING_OP=""
    _state_mark_installed "${container}" "${tool}"
}

run_start() {
    local container="$1" tool="$2" pid
    if [[ "${tool}" != "viewer" ]]; then
        require_installed "${container}" "${tool}"
        if pid="$(service_pid "${container}" "${tool}")"; then
            log_warn "${tool} is already running (PID ${pid}) in '${container}'."
            return 0
        fi
    fi
    warn_outside_links "${container}" "${tool}"
    "start_${tool}" "${container}"
}

# A container sees only its own home directory. Links in a tool's folders that lead
# to other places on this computer (e.g. a shared models folder) are broken inside.
warn_outside_links() {
    local container="$1" tool="$2" home p link target
    local -a found=()
    home="$(realpath "${BASE_DIR}/${container}")" || return 0
    for p in $(tool_all_paths "${container}" "${tool}"); do
        while IFS= read -r -d '' link; do
            # Links to nowhere are not our business, and system paths exist inside too
            target="$(realpath -e "${link}" 2>/dev/null)" || continue
            case "${target}/" in "${home}"/*|/usr/*|/etc/*|/dev/*|/proc/*) continue ;; esac
            found+=("${link} -> ${target}")
        done < <(find "${BASE_DIR}/${container}/${p}" -maxdepth 5 \
                     \( -name '.venv*' -o -name .git -o -name node_modules \) -prune -o -type l -print0 2>/dev/null)
    done
    (( ${#found[@]} > 0 )) || return 0
    log_warn "${tool}: these links lead outside the container's home, so ${tool} cannot use them there:"
    printf '            %s\n' "${found[@]:0:10}"
    if (( ${#found[@]} > 10 )); then printf '            ... and %d more\n' $(( ${#found[@]} - 10 )); fi
    log_info "Move the real files into ${BASE_DIR}/${container} and link to them from the old place instead."
}

# ------------------------------------------------------------------------------
# FILE REMOVAL
# ------------------------------------------------------------------------------
# Existing user-data paths of a tool (relative to the container home), one per line
tool_data_paths() {
    local p
    for p in ${TOOL_DATA[$2]:-}; do
        if [[ -e "${BASE_DIR}/$1/${p}" ]]; then echo "${p}"; fi
    done
}

# Everything that belongs to a tool, data included
tool_all_paths() {
    local p
    for p in ${TOOL_PATHS[$2]:-}; do
        if [[ -e "${BASE_DIR}/$1/${p}" ]]; then echo "${p}"; fi
    done
}

# Deletes application files. TOOL_DATA entries survive: each one is either a whole
# TOOL_PATHS entry or a direct child of a TOOL_PATHS directory.
remove_app_files() {
    local container="$1" tool="$2" data p child rel
    data=" ${TOOL_DATA[${tool}]:-} "
    for p in ${TOOL_PATHS[${tool}]:-}; do
        [[ "${data}" == *" ${p} "* ]] && continue
        if [[ "${data}" != *" ${p}/"* ]]; then
            remove_inside "${container}" "${p}"
            continue
        fi
        while IFS= read -r -d '' child; do
            rel="${p}/${child##*/}"
            [[ "${data}" == *" ${rel} "* ]] || remove_inside "${container}" "${rel}"
        done < <(find "${BASE_DIR}/${container}/${p}" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
    done
}

purge_tool_files() {
    local container="$1" tool="$2" p
    for p in ${TOOL_PATHS[${tool}]:-}; do
        remove_inside "${container}" "${p}"
    done
}
