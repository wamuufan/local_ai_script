#!/usr/bin/env bash
# ==============================================================================
#  bin/package.sh — list / info / outdated / rollback
# ==============================================================================

set -euo pipefail

_github_head() {
    git ls-remote "https://github.com/$1.git" HEAD 2>/dev/null | awk '{print $1}' || true
}

_pypi_latest() {
    local json
    json="$(curl -fsSL -m 20 "https://pypi.org/pypi/$1/json" 2>/dev/null)" || return 0
    if [[ "${json}" =~ \"version\":\ ?\"([^\"]+)\" ]]; then echo "${BASH_REMATCH[1]}"; fi
}

# Newest upstream version (or git commit for tools installed from source)
latest_revision() {
    local hook="latest_revision_$1"
    if declare -f "${hook}" >/dev/null 2>&1; then "${hook}" 2>/dev/null || true; fi
}

# Installed counterpart of latest_revision
tool_revision() {
    local hook="tool_revision_$2"
    if declare -f "${hook}" >/dev/null 2>&1; then
        "${hook}" "$1" 2>/dev/null || true
    else
        tool_version "$1" "$2"
    fi
}

_short_rev() { if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "${1:0:8}"; else echo "$1"; fi; }

cmd_list() {
    local container tool st version updated found=false containers
    containers="$(get_all_containers)"
    printf "${BOLD}%-16s %-12s %-24s %-12s %s${RESET}\n" "CONTAINER" "TOOL" "VERSION" "STATE" "UPDATED"
    for container in ${containers}; do
        for tool in $(get_supported_tools); do
            st="$(tool_install_state "${container}" "${tool}")"
            [[ "${st}" == "absent" ]] && continue
            found=true
            version="$(tool_version "${container}" "${tool}")"
            updated="$(state_get "${container}" "${tool}" updated_at)"
            printf "%-16s %-12s %-24s %-12s %s\n" "${container}" "${tool}" "${version:--}" "${st}" "${updated%%T*}"
        done
    done
    hint_legacy_containers
    if [[ "${found}" == "false" ]]; then
        log_info "Nothing installed yet. Available tools: $(get_supported_tools)"
    fi
}

cmd_info() {
    local target="${1:-}" container="" tool p
    [[ -z "${target}" ]] && die "Usage: localai.sh info <tool> | <container>:<tool>"
    tool="${target#*:}"
    [[ "${target}" == *":"* ]] && container="${target%%:*}"
    _validate_tool_name "${tool}"
    printf "${BOLD}%s${RESET} — %s\n" "${TOOL_TITLE[${tool}]:-${tool}}" "${TOOL_DESC[${tool}]:-}"
    if [[ -n "${TOOL_PORT[${tool}]:-}" ]]; then
        printf "  %-12s %s\n" "Port:" "${TOOL_PORT[${tool}]} (default)"
    fi
    printf "  %-12s %s\n" "Your data:" "${TOOL_DATA[${tool}]:-none}"
    [[ -z "${container}" ]] && return 0

    assert_container_exists "${container}"
    printf "  %-12s %s\n" "State:" "$(get_tool_status_in_container "${container}" "${tool}")"
    printf "  %-12s %s\n" "Version:" "$(tool_version "${container}" "${tool}")"
    if can_rollback "${container}" "${tool}"; then
        printf "  %-12s %s\n" "Previous:" "$(state_get "${container}" "${tool}" prev_version)"
    fi
    for p in $(tool_data_paths "${container}" "${tool}"); do
        printf "  %-12s %s\n" "Data size:" "$(path_size "${container}" "${p}")  ${BASE_DIR}/${container}/${p}"
    done
}

path_size() { du -sh "${BASE_DIR}/$1/$2" 2>/dev/null | awk '{print $1}' || true; }

cmd_outdated() {
    local container tool cur latest containers any=false
    declare -A cache=()
    containers="$(get_all_containers)"
    printf "${BOLD}%-16s %-12s %-16s %-16s${RESET}\n" "CONTAINER" "TOOL" "CURRENT" "LATEST"
    for container in ${containers}; do
        for tool in $(get_supported_tools); do
            [[ "$(tool_install_state "${container}" "${tool}")" == "installed" ]] || continue
            declare -f "latest_revision_${tool}" >/dev/null 2>&1 || continue
            [[ -n "${cache[${tool}]+x}" ]] || cache[${tool}]="$(latest_revision "${tool}")"
            latest="${cache[${tool}]}"
            cur="$(tool_revision "${container}" "${tool}")"
            [[ -n "${cur}" && "${cur}" == "${latest}" ]] && continue
            any=true
            printf "%-16s %-12s %-16s %-16s\n" "${container}" "${tool}" \
                "$(_short_rev "${cur:-unknown}")" "$(_short_rev "${latest:-unknown}")"
        done
    done
    if [[ "${any}" == "false" ]]; then log_success "Everything is up to date."; fi
}

cmd_rollback() {
    local usage="Usage: localai.sh rollback [-y] <container>:<tool>" yes=0
    local -a targets=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) yes=1 ;;
            -*) die "Unknown option for rollback: $1" ;;
            *) targets+=("$1") ;;
        esac
        shift
    done
    (( ${#targets[@]} == 1 )) || die "${usage}"
    _validate_target_args "${usage}" "${targets[0]}"
    local container="${targets[0]%%:*}" tool="${targets[0]#*:}"
    _validate_tool_name "${tool}"
    can_rollback "${container}" "${tool}" || die "No previous version of ${tool} is stored in '${container}'."
    if service_pid "${container}" "${tool}" >/dev/null; then
        die "${tool} is running. Stop it first: localai.sh stop ${container}:${tool}"
    fi
    log_info "${tool}: $(tool_version "${container}" "${tool}") → $(state_get "${container}" "${tool}" prev_version)"
    if [[ "${tool}" == "openwebui" ]]; then
        log_warn "The chat database is not rolled back. If the newer version already upgraded it, the older one may refuse to start; run rollback again to return."
    fi
    if (( yes == 0 )); then
        confirm "Proceed?" || { log_info "Aborted."; return 0; }
    fi
    _acquire_container_lock "${container}"
    swap_with_snapshot "${container}" "${tool}" || die "Rollback failed; the current version was left in place."
    _release_container_lock "${container}"
    log_success "${tool} is now at $(tool_version "${container}" "${tool}"). Run rollback again to undo."
}
