#!/usr/bin/env bash
# ==============================================================================
#  bin/tools/viewer.sh — WebKitGTK Native App Viewer Tool Module
# ==============================================================================

set -euo pipefail

TOOL_TITLE[viewer]="Viewer"
TOOL_DESC[viewer]="Lightweight WebKitGTK app window (~45 MB RAM)"
TOOL_PATHS[viewer]=".localai/viewer .local/bin/localai-viewer"

# The viewer runs in a small container of its own, started for each window and gone
# when it closes. Only that container sees the display, sound and clipboard; the AI
# containers never do.
readonly VIEWER_IMAGE="localhost/localai-viewer"

# Installs the packages in a temporary container and saves it as an image, the same
# way tool containers are set up. The output is kept in log/viewer-build.log.
_build_viewer_image() {
    local builder="localai-viewer-build" log_f="${LOG_DIR}/viewer-build.log" rc=0
    podman rm -f -t 1 "${builder}" >/dev/null 2>&1 || true
    # Chained with && because "set -e" has no effect inside a tested command
    {
        podman create --name "${builder}" --network host --security-opt label=disable \
            "${BASE_IMAGE}" sleep infinity >/dev/null &&
        podman start "${builder}" >/dev/null &&
        podman exec --env DEBIAN_FRONTEND=noninteractive "${builder}" bash -c '
            set -e
            apt-get update -q
            if apt-cache show gir1.2-webkit2-4.1 >/dev/null 2>&1; then
                toolkit="gir1.2-gtk-3.0 gir1.2-webkit2-4.1"
            else
                toolkit="gir1.2-gtk-4.0 gir1.2-webkit-6.0"
            fi
            apt-get install -y -q --no-install-recommends python3 python3-gi $toolkit \
                libgl1-mesa-dri libegl1 libgles2 adwaita-icon-theme fonts-dejavu-core ca-certificates \
                gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav gstreamer1.0-pulseaudio
            apt-get clean
            rm -rf /var/lib/apt/lists/*
        ' &&
        podman stop -t 1 "${builder}" >/dev/null &&
        podman commit -q "${builder}" "${VIEWER_IMAGE}" >/dev/null
    } 2>&1 | tee "${log_f}" || rc=1
    podman rm -f -t 1 "${builder}" >/dev/null 2>&1 || true
    if (( rc != 0 )); then log_info "Details: ${log_f}"; fi
    return "${rc}"
}

install_viewer() {
    local container="$1"
    log_header "Installing Native WebKitGTK Viewer → ${container}"
    if podman image exists "${VIEWER_IMAGE}"; then
        log_info "The viewer image is already there (shared by all containers)."
    else
        _ensure_base_image
        log_info "Building the viewer image (once, shared by all containers)..."
        notify_desktop "Setting up the app window (first time only). This takes a few minutes; it opens by itself."
        _build_viewer_image || die "The viewer image could not be built."
    fi
    mkdir -p "${BASE_DIR}/${container}/.localai"
    : > "${BASE_DIR}/${container}/.localai/viewer"
    # Launcher of older versions, which ran inside the tool container
    remove_inside "${container}" .local/bin/localai-viewer
    log_success "Viewer is ready in '${container}'. Open a tool with: localai.sh open ${container}:<tool>"
}

is_installed_viewer() {
    [[ -f "${BASE_DIR}/$1/.localai/viewer" ]] && podman image exists "${VIEWER_IMAGE}"
}

update_viewer() {
    log_header "Updating Viewer → $1"
    _ensure_base_image
    local old new
    old="$(podman image inspect -f '{{.Id}}' "${VIEWER_IMAGE}" 2>/dev/null || true)"
    _build_viewer_image || die "The viewer image could not be rebuilt; the old one is still in use."
    new="$(podman image inspect -f '{{.Id}}' "${VIEWER_IMAGE}" 2>/dev/null || true)"
    # The replaced image (2 GB) would stay behind without a name
    if [[ -n "${old}" && "${old}" != "${new}" ]]; then podman rmi "${old}" >/dev/null 2>&1 || true; fi
    log_success "Viewer updated."
}

uninstall_viewer() {
    local container="$1" f used=false
    log_header "Uninstalling Viewer ← ${container}"
    stop_viewer "${container}"
    remove_app_files "${container}" viewer
    remove_desktop_entries "${container}"
    for f in "${BASE_DIR}"/*/.localai/viewer; do [[ -f "${f}" ]] && used=true; done
    if [[ "${used}" == "false" ]]; then podman rmi "${VIEWER_IMAGE}" >/dev/null 2>&1 || true; fi
    log_success "Viewer uninstalled from '${container}'."
}

start_viewer() { die "Use: localai.sh open $1:<tool>"; }

stop_viewer() {
    local ids; ids="$(podman ps -q --filter "label=localai.viewer=$1" 2>/dev/null || true)"
    # shellcheck disable=SC2086
    [[ -n "${ids}" ]] && podman stop -t 3 ${ids} >/dev/null
    return 0
}

# open_viewer_window <container> <tool> <url> <title> <app_id> <icon>
open_viewer_window() {
    local container="$1" tool="$2" url="$3" title="$4" app_id="$5" icon="$6"
    local home_dir="${BASE_DIR}/${container}" runtime="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" sock
    local -a args=(
        --rm
        --label "localai.viewer=${container}"
        --userns keep-id --user "$(id -u):$(id -g)"
        --network host
        --security-opt label=disable
        --shm-size 512m --stop-signal SIGKILL
        # Page settings (local storage) are kept in the container's home, as before
        --volume "${home_dir}:${home_dir}" --workdir "${home_dir}" --env "HOME=${home_dir}"
        --volume "${SCRIPT_DIR}/bin/viewer/localai-viewer.py:/usr/local/bin/localai-viewer:ro"
        --env LANG=C.UTF-8
        # No desktop bus in here, and WebKit's own sandbox cannot nest in a container
        --env NO_AT_BRIDGE=1 --env GTK_A11Y=none --env WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1
    )

    sock="${WAYLAND_DISPLAY:-}"
    [[ -n "${sock}" && "${sock}" != /* ]] && sock="${runtime}/${sock}"
    if [[ -n "${sock}" && -S "${sock}" ]]; then
        args+=(--volume "${sock}:/tmp/localai-wayland" --env WAYLAND_DISPLAY=/tmp/localai-wayland --env GDK_BACKEND=wayland)
    elif [[ -n "${DISPLAY:-}" ]]; then
        args+=(--env "DISPLAY=${DISPLAY}" --env GDK_BACKEND=x11)
        [[ -d /tmp/.X11-unix ]] && args+=(--volume /tmp/.X11-unix:/tmp/.X11-unix:ro)
        local xauth="${XAUTHORITY:-${HOME}/.Xauthority}"
        [[ -f "${xauth}" ]] && args+=(--volume "${xauth}:/tmp/localai-xauth:ro" --env XAUTHORITY=/tmp/localai-xauth)
    else
        die "No graphical session found. Open the page in a browser instead: ${url}"
    fi
    [[ -S "${runtime}/pulse/native" ]] && args+=(--volume "${runtime}/pulse/native:/tmp/localai-pulse" --env PULSE_SERVER=unix:/tmp/localai-pulse)
    [[ -d /dev/dri ]] && args+=(--device /dev/dri)
    [[ -d /usr/share/fonts ]] && args+=(--volume /usr/share/fonts:/usr/local/share/fonts:ro)
    [[ -n "${icon}" && -f "${icon}" ]] && args+=(--volume "${icon}:${icon}:ro")

    ensure_service_log_dir "${container}"
    local log_f; log_f="$(service_log_file "${container}" "viewer_${tool}")"
    nohup podman run "${args[@]}" "${VIEWER_IMAGE}" \
        python3 /usr/local/bin/localai-viewer "${url}" "${title}" "${app_id}" "${icon}" >"${log_f}" 2>&1 </dev/null &
    local pid=$!
    sleep 2
    if ! kill -0 "${pid}" 2>/dev/null && ! wait "${pid}"; then
        log_error "The window could not be opened. Last log lines:"
        _show_log_tail "${log_f}" 10
        return 1
    fi
    disown "${pid}" 2>/dev/null || true
    log_success "Window opened."
}

# remove_desktop_entries <container> [tool...]   (no tools: all of them)
# Exact names only: "localai-llm-*" would also match a container called "llm-2".
remove_desktop_entries() {
    local container="$1" dir="${HOME}/.local/share/applications" t; shift
    # shellcheck disable=SC2046
    (( $# > 0 )) || set -- $(get_supported_tools)
    for t in "$@"; do rm -f "${dir}/localai-${container}-${t}.desktop"; done
    update-desktop-database "${dir}" >/dev/null 2>&1 || true
}

# First file with the given name, or nothing
_find_icon() { find "$1" -name "$2" -print -quit 2>/dev/null || true; }

ensure_viewer_desktop_entry() {
    local container="$1"
    local tool="$2"
    local title="${3:-${tool}}"
    local home_dir="${BASE_DIR}/${container}"

    local icon_dir="${HOME}/.local/share/icons/localai"
    local app_dir="${HOME}/.local/share/applications"
    mkdir -p "${icon_dir}" "${app_dir}"

    local target_icon="${icon_dir}/${tool}.png"
    if [[ ! -f "${target_icon}" ]]; then
        local found_icon=""
        case "${tool}" in
            comfyui)
                found_icon="$(_find_icon "${home_dir}/comfyui" "comfy-icon-192.png")"
                [[ -z "${found_icon}" ]] && found_icon="$(_find_icon "${home_dir}/comfyui" "favicon.ico")"
                ;;
            openwebui)
                found_icon="$(_find_icon "${home_dir}/.openwebui" "logo.png")"
                [[ -z "${found_icon}" ]] && found_icon="$(_find_icon "${home_dir}/.openwebui" "favicon.png")"
                ;;
            iopaint)
                found_icon="$(_find_icon "${home_dir}/iopaint" "*.png")"
                ;;
        esac

        if [[ -n "${found_icon}" && -f "${found_icon}" ]]; then
            cp "${found_icon}" "${target_icon}" 2>/dev/null || true
        fi
    fi

    local desktop_icon="applications-science"
    if [[ -f "${target_icon}" ]]; then
        desktop_icon="${target_icon}"
    fi

    local desktop_file="${app_dir}/localai-${container}-${tool}.desktop"
    cat << EOF > "${desktop_file}"
[Desktop Entry]
Type=Application
Name=${title} (${container})
GenericName=AI Application
Exec="${SCRIPT_DIR}/localai.sh" open ${container}:${tool}
Path=${SCRIPT_DIR}
Icon=${desktop_icon}
StartupWMClass=localai-${container}-${tool}
Terminal=false
NoDisplay=false
StartupNotify=true
Categories=Graphics;Development;
Keywords=AI;${tool};
EOF
    if command -v kbuildsycoca6 &>/dev/null; then
        kbuildsycoca6 2>/dev/null || true
    elif command -v update-desktop-database &>/dev/null; then
        update-desktop-database "${app_dir}" 2>/dev/null || true
    fi
}
