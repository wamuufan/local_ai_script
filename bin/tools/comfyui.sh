#!/usr/bin/env bash
# ==============================================================================
#  bin/tools/comfyui.sh — ComfyUI Tool Module
# ==============================================================================

set -euo pipefail

TOOL_TITLE[comfyui]="ComfyUI"
TOOL_DESC[comfyui]="Node-based image and video generation"
TOOL_PORT[comfyui]=8188
TOOL_PORT_KEY[comfyui]=COMFYUI_PORT
TOOL_PATHS[comfyui]="comfyui .comfyui.env .comfyui.user.env"
TOOL_DATA[comfyui]="comfyui/models comfyui/output comfyui/input comfyui/custom_nodes comfyui/user comfyui/extra_model_paths.yaml"
TOOL_VENV[comfyui]=comfyui/.venv
TOOL_REPO[comfyui]=comfyui
TOOL_PACKAGES[comfyui]="python3 python3-venv python3-dev python3-pip git curl ca-certificates zstd lz4 pigz tar gzip unzip xz-utils libgl1 libglib2.0-0 libsm6 libxext6 libxrender-dev ffmpeg procps pciutils jq libzstd-dev libtcmalloc-minimal4"
TOOL_PROC[comfyui]="comfyui/main.py"

tool_revision_comfyui() { git -C "${BASE_DIR}/$1/comfyui" rev-parse HEAD; }
tool_version_comfyui() {
    local dir="${BASE_DIR}/$1/comfyui" v
    v="$(sed -n 's/^__version__ *= *"\(.*\)"/\1/p' "${dir}/comfyui_version.py" 2>/dev/null || true)"
    echo "${v:+${v} }($(git -C "${dir}" rev-parse --short=8 HEAD))"
}
latest_revision_comfyui() { _github_head comfyanonymous/ComfyUI; }

install_comfyui() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local comfy_dir="${home_dir}/comfyui"

    ensure_nvidia_host_ready

    local install_manager="true"
    if [[ "${LOCALAI_NO_COMFYUI_MANAGER:-0}" == "1" ]]; then
        install_manager="false"
    else
        local active_conf
        if active_conf="$(resolve_config_file "${container}")"; then
            local conf_mgr
            conf_mgr="$(get_config_value "${active_conf}" "comfyui" "COMFYUI_INSTALL_MANAGER" 2>/dev/null || true)"
            [[ "${conf_mgr,,}" == "false" || "${conf_mgr}" == "0" ]] && install_manager="false"
        fi
    fi

    log_header "Installing ComfyUI → ${container}"
    log_info "Estimated time: 5-20 min depending on network (PyTorch is the largest download)."

    local avail_kb
    avail_kb="$(df -Pk "${home_dir}" 2>/dev/null | awk 'END {print $4}')" || avail_kb=0
    if (( avail_kb > 0 && avail_kb < 10485760 )); then
        log_warn "Low disk space detected (<10 GB free on ${home_dir}). ComfyUI installation requires significant disk space."
    fi

    steps_begin 7

    log_step "Installing system dependencies..."
    ensure_base_packages "${container}" ${TOOL_PACKAGES[comfyui]}

    log_step "Cloning ComfyUI repository..."
    container_exec "${container}" bash -c "
        set -e
        # Look at .git itself: a plain folder could sit inside some other repository
        if [[ -d '${comfy_dir}/.git' ]] && git -C '${comfy_dir}' rev-parse HEAD &>/dev/null; then
            echo '     ComfyUI git repository found, pulling latest changes...'
            git -C '${comfy_dir}' pull --ff-only --progress || git -C '${comfy_dir}' pull --rebase --progress || {
                echo 'ERROR: Git update failed. Local changes or merge conflicts exist in ComfyUI directory.' >&2
                echo 'Please resolve conflicts manually inside the container using: localai.sh shell ${container}' >&2
                exit 1
            }
        else
            # The folder may hold models and outputs kept by an earlier uninstall:
            # attach a repository to it instead of replacing it.
            mkdir -p '${comfy_dir}'
            git -C '${comfy_dir}' init -q
            git -C '${comfy_dir}' remote add origin https://github.com/comfyanonymous/ComfyUI.git 2>/dev/null || true
            branch=\$(git ls-remote --symref https://github.com/comfyanonymous/ComfyUI.git HEAD | sed -n 's#^ref: refs/heads/\([^[:space:]]*\).*#\1#p')
            git -C '${comfy_dir}' remote set-branches origin \"\${branch}\"
            git -C '${comfy_dir}' fetch --progress --depth=1 origin \"+refs/heads/\${branch}:refs/remotes/origin/\${branch}\"
            git -C '${comfy_dir}' checkout -q -f -B \"\${branch}\" --track \"origin/\${branch}\"
        fi
    "

    log_step "Creating Python virtual environment..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        ensure_python_venv '${comfy_dir}/.venv'
    "

    log_step "Installing Python dependencies (large download, this may take a while)..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
        source '${comfy_dir}/.venv/bin/activate' || { echo 'Failed to activate Python virtual environment' >&2; exit 1; }
        export PIP_CACHE_DIR='${home_dir}/.cache/pip'
        export PIP_PROGRESS_BAR=on
        mkdir -p \"\${PIP_CACHE_DIR}\"

        echo '     [1/3] Upgrading pip...'
        pip install --upgrade pip
        echo '     [2/3] Installing PyTorch...'
        pip_install_torch torch torchvision torchaudio
        if command -v nvidia-smi &>/dev/null; then
            echo '     Installing xformers (optional)...'
            pip install xformers || echo '     [!] xformers install failed (optional) — continuing without it.'
        else
            echo '     Note: only NVIDIA GPUs are passed to containers; ComfyUI will run on the CPU.'
        fi
        echo '     [3/3] Installing ComfyUI requirements...'
        pip_install_pkg -r '${comfy_dir}/requirements.txt' 'numpy>=1.25.0,<2.5' 'pillow>=10.1.0,<13.0.0'
    "

    if [[ "${install_manager}" == "true" ]]; then
        log_step "Installing ComfyUI-Manager extension (custom_nodes/ComfyUI-Manager)..."
        container_exec "${container}" bash -c "
            set -e
            ${CONTAINER_HELPERS}
            export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
            mkdir -p '${comfy_dir}/custom_nodes'
            if [[ -d '${comfy_dir}/custom_nodes/ComfyUI-Manager/.git' ]]; then
                echo '     ComfyUI-Manager git repository found, updating...'
                git -C '${comfy_dir}/custom_nodes/ComfyUI-Manager' pull --ff-only --progress || true
            else
                echo '     Cloning ComfyUI-Manager...'
                rm -rf '${comfy_dir}/custom_nodes/ComfyUI-Manager'
                git clone --progress --depth=1 https://github.com/ltdrdata/ComfyUI-Manager.git '${comfy_dir}/custom_nodes/ComfyUI-Manager'
            fi
            if [[ -f '${comfy_dir}/custom_nodes/ComfyUI-Manager/requirements.txt' ]]; then
                echo '     Installing ComfyUI-Manager dependencies...'
                source '${comfy_dir}/.venv/bin/activate'
                pip_install_pkg -r '${comfy_dir}/custom_nodes/ComfyUI-Manager/requirements.txt' 'numpy>=1.25.0,<2.5' 'pillow>=10.1.0,<13.0.0'
            fi
        "
    else
        log_step "Skipping ComfyUI-Manager installation (--no-install-comfyui-manager)..."
    fi

    log_step "Creating model folders and writing runtime configuration..."
    mkdir -p \
        "${comfy_dir}/models/checkpoints" \
        "${comfy_dir}/models/loras" \
        "${comfy_dir}/models/vae" \
        "${comfy_dir}/models/controlnet" \
        "${comfy_dir}/models/clip" \
        "${comfy_dir}/output" \
        "${comfy_dir}/input" \
        "${comfy_dir}/custom_nodes" \
        "${home_dir}/.run"

    local extra_args="--preview-method none"
    if container_has_gpu "${container}"; then
        extra_args="--preview-method auto --enable-triton-backend --reserve-vram 0.6"
    fi

    cat > "${home_dir}/.comfyui.env" <<EOF
# ComfyUI runtime environment — auto-generated by localai.sh
export COMFYUI_DIR="${comfy_dir}"
export COMFYUI_VENV="${comfy_dir}/.venv"
export COMFYUI_EXTRA_ARGS="${extra_args}"
EOF

    log_step "Verifying PyTorch installation in ComfyUI environment..."
    if ! container_exec "${container}" bash -c "source '${comfy_dir}/.venv/bin/activate' && python3 -c 'import torch; print(\"     PyTorch version:\", torch.__version__, \"| CUDA available:\", torch.cuda.is_available())'"; then
        die "ComfyUI PyTorch verification failed. Installation may be incomplete."
    fi
    steps_end

    log_success "ComfyUI installed successfully in '${container}'."
    if [[ -n "$(find "${comfy_dir}/custom_nodes" -mindepth 1 -maxdepth 1 -type d ! -name 'ComfyUI-Manager' ! -name '__pycache__' 2>/dev/null)" ]]; then
        log_warn "Custom nodes are present. If any fail to load, use ComfyUI-Manager's 'Try fix' to reinstall their dependencies."
    fi
    log_info    "App directory  : ${comfy_dir}"
    log_info    "Models folder  : ${comfy_dir}/models/checkpoints/"
    log_info    "Web UI         : http://localhost:8188  (after start)"
}

is_installed_comfyui() { [[ -f "${BASE_DIR}/$1/comfyui/main.py" && -f "${BASE_DIR}/$1/.comfyui.env" && -d "${BASE_DIR}/$1/comfyui/.venv" ]]; }

update_comfyui() {
    local container="$1"
    local comfy_dir="${BASE_DIR}/${container}/comfyui"
    log_header "Updating ComfyUI → ${container}"
    steps_begin 4
    log_step "Pulling latest ComfyUI source (git)..."
    container_exec "${container}" bash -c "
        set -e
        old=\$(git -C '${comfy_dir}' rev-parse --short HEAD)
        git -C '${comfy_dir}' pull --ff-only --progress
        new=\$(git -C '${comfy_dir}' rev-parse --short HEAD)
        if [[ \"\${old}\" == \"\${new}\" ]]; then
            echo \"     Source already up to date (\${new}).\"
        else
            echo \"     Updated \${old} → \${new}:\"
            git -C '${comfy_dir}' --no-pager log --oneline \"\${old}..\${new}\" | head -n 10 | sed 's/^/       /' || true
        fi
    "
    log_step "Updating Python requirements..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
        source '${comfy_dir}/.venv/bin/activate'
        export PIP_PROGRESS_BAR=on
        pip_install_pkg -r '${comfy_dir}/requirements.txt' 'numpy>=1.25.0,<2.5' 'pillow>=10.1.0,<13.0.0'
    "
    log_step "Updating ComfyUI-Manager (if installed)..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
        if [[ -d '${comfy_dir}/custom_nodes/ComfyUI-Manager/.git' ]]; then
            echo '     Updating ComfyUI-Manager...'
            git -C '${comfy_dir}/custom_nodes/ComfyUI-Manager' pull --ff-only --progress || true
            source '${comfy_dir}/.venv/bin/activate'
            if [[ -f '${comfy_dir}/custom_nodes/ComfyUI-Manager/requirements.txt' ]]; then
                pip_install_pkg -r '${comfy_dir}/custom_nodes/ComfyUI-Manager/requirements.txt' 'numpy>=1.25.0,<2.5' 'pillow>=10.1.0,<13.0.0'
            fi
        else
            echo '     ComfyUI-Manager is not installed (skipping).'
        fi
    "
    log_step "Checking if a restart is needed..."
    if [[ "$(get_tool_status_in_container "${container}" comfyui)" == running* ]]; then
        log_warn "ComfyUI is running with the old version. Apply with: localai.sh restart ${container}:comfyui"
    else
        log_info "ComfyUI is not running; new version will be used on next start."
    fi
    steps_end
    log_success "ComfyUI updated in '${container}'."
}

start_comfyui() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local pid_f; pid_f="$(pid_file "${container}" "comfyui")"
    local log_f; log_f="$(service_log_file "${container}" comfyui)"

    local user_env="${home_dir}/.comfyui.user.env"
    local active_conf
    if active_conf="$(resolve_config_file "${container}")"; then
        extract_tool_config "${active_conf}" "comfyui" > "${user_env}"
        if [[ -s "${user_env}" ]]; then
            log_info "Loaded configuration options from $(basename "${active_conf}") [comfyui]."
        fi
    else
        extract_tool_config "" "comfyui" > "${user_env}"
        log_debug "No active configuration file found. Using built-in aggressive_release fallback for comfyui."
    fi

    local target_port="8188"
    if [[ -f "${user_env}" ]]; then
        local env_port
        env_port="$(awk -F'=' '/^[ \t]*export[ \t]+COMFYUI_PORT=/ {gsub(/"/, "", $2); print $2}' "${user_env}" | tail -n 1)"
        if [[ -n "${env_port}" && "${env_port}" =~ ^[0-9]+$ ]]; then
            target_port="${env_port}"
        fi
    fi

    # Without --cpu, ComfyUI stops at startup when there is no GPU. The VRAM modes
    # cannot be combined with it, so they are dropped.
    local cpu_only=0
    if ! container_has_gpu "${container}"; then
        cpu_only=1
        log_info "No GPU in '${container}': ComfyUI will run on the CPU (slow)."
    fi

    local start_script="
        set -e
        source '${home_dir}/.comfyui.env' 2>/dev/null || true
        source '${home_dir}/.comfyui.user.env' 2>/dev/null || true
        if [[ ${cpu_only} == 1 ]]; then
            args='--cpu'
            for a in \${COMFYUI_EXTRA_ARGS:-}; do
                case \"\${a}\" in --cpu|--gpu-only|--highvram|--normalvram|--lowvram|--novram) ;; *) args+=\" \${a}\" ;; esac
            done
            COMFYUI_EXTRA_ARGS=\"\${args}\"
        fi
        source \"\${COMFYUI_VENV}/bin/activate\"
        nohup python3 \"\${COMFYUI_DIR}/main.py\" \
            --listen \"\${COMFYUI_HOST:-127.0.0.1}\" \
            --port \"\${COMFYUI_PORT:-8188}\" \
            \${COMFYUI_EXTRA_ARGS:-} \
            >> '${log_f}' 2>&1 &
        echo \"\$!\" > '${pid_f}'
    "

    start_service_in_container "${container}" "comfyui" "${target_port}" "python" "${start_script}" 45 "http://localhost:${target_port}"
}

stop_comfyui() {
    stop_service_in_container "$1" "comfyui" 15
}

uninstall_comfyui() {
    local container="$1"

    log_header "Uninstalling ComfyUI ← ${container}"
    run_with_spinner "Removing ComfyUI files" remove_app_files "${container}" comfyui
    log_success "ComfyUI uninstalled from '${container}'."
}
