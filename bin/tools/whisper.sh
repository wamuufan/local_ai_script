#!/usr/bin/env bash
# ==============================================================================
#  bin/tools/whisper.sh — Whisper (Speaches) Tool Module
# ==============================================================================

set -euo pipefail

TOOL_TITLE[whisper]="Whisper"
TOOL_DESC[whisper]="Speech-to-text and subtitles (Speaches / faster-whisper)"
TOOL_PORT[whisper]=8083
TOOL_PORT_KEY[whisper]=WHISPER_PORT
TOOL_PATHS[whisper]="whisper .whisper.env .whisper.user.env"
TOOL_DATA[whisper]="whisper/models .whisper.user.env"
TOOL_VENV[whisper]=whisper/.venv
TOOL_PACKAGES[whisper]="git curl ca-certificates ffmpeg procps jq python3 python3-venv python3-dev python3-pip libtcmalloc-minimal4"
TOOL_PROC[whisper]="speaches.main"

tool_version_whisper() { venv_package_version "$1" whisper speaches; }
tool_revision_whisper() {
    cat "${BASE_DIR}/$1/whisper/.venv"/lib/python*/site-packages/speaches-*.dist-info/direct_url.json | grep -oE '[0-9a-f]{40}' | head -n 1
}
latest_revision_whisper() { _github_head speaches-ai/speaches; }

install_whisper() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local whisper_dir="${home_dir}/whisper"
    local models_dir="${whisper_dir}/models"

    log_header "Installing Whisper (Speaches) → ${container}"
    log_info "Estimated time: 3-15 min depending on network (PyTorch is the largest download)."

    local avail_kb
    avail_kb="$(df -Pk "${home_dir}" 2>/dev/null | awk 'END {print $4}')" || avail_kb=0
    if (( avail_kb > 0 && avail_kb < 5242880 )); then
        log_warn "Low disk space detected (<5 GB free). Whisper models require sufficient disk space."
    fi

    steps_begin 5

    log_step "Installing system dependencies (ffmpeg, etc.)..."
    ensure_base_packages "${container}" ${TOOL_PACKAGES[whisper]}

    log_step "Creating Python virtual environment..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        mkdir -p '${whisper_dir}'
        rm -rf '${whisper_dir}/conda'
        ensure_python_venv '${whisper_dir}/.venv'
    "

    log_step "Installing Speaches (faster-whisper) and PyTorch (large download)..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
        source '${whisper_dir}/.venv/bin/activate'
        export PIP_CACHE_DIR='${home_dir}/.cache/pip'
        export PIP_PROGRESS_BAR=on
        mkdir -p \"\${PIP_CACHE_DIR}\"

        echo '     [1/3] Upgrading pip tooling...'
        pip install --upgrade pip setuptools wheel huggingface_hub
        echo '     [2/3] Installing PyTorch...'
        pip_install_torch torch torchvision torchaudio
        echo '     [3/3] Installing Speaches...'
        pip_install_pkg audioop-lts git+https://github.com/speaches-ai/speaches.git
    "

    log_step "Writing runtime configuration..."
    mkdir -p "${models_dir}" "${home_dir}/.run"

    local default_device="cpu"
    local default_compute="int8"
    if container_has_gpu "${container}"; then
        default_device="cuda"
        default_compute="float16"
    fi

    cat > "${home_dir}/.whisper.env" <<EOF
# Whisper (Speaches) runtime environment
export WHISPER_DIR="${whisper_dir}"
export WHISPER_VENV="${whisper_dir}/.venv"
export HF_HOME="${models_dir}"
export WHISPER_DEFAULT_DEVICE="${default_device}"
export WHISPER_COMPUTE_TYPE="${default_compute}"
EOF
    log_info "Device: ${default_device} / compute type: ${default_compute}"

    log_step "Verifying Whisper installation..."
    if ! container_exec "${container}" bash -c "source '${whisper_dir}/.venv/bin/activate' && python3 -c 'import speaches' &>/dev/null"; then
        die "Speaches verification failed. Installation may be incomplete."
    fi
    steps_end

    log_success "Whisper engine installed successfully in '${container}'."
    log_warn    "NO MODEL DOWNLOADED YET! You must pull a model before starting."
    log_info    "Run this command to download a model:"
    log_info    "  localai.sh model pull ${container}:whisper Systran/faster-whisper-large-v3"
}

is_installed_whisper() { venv_package_version "$1" whisper speaches >/dev/null; }

update_whisper() {
    local container="$1"
    local whisper_dir="${BASE_DIR}/${container}/whisper"

    log_header "Updating Whisper → ${container}"
    steps_begin 2
    log_step "Upgrading speaches and huggingface_hub via pip..."
    container_exec "${container}" bash -c "
        set -e
        ${CONTAINER_HELPERS}
        export LOCALAI_IGNORE_REQUIRES_PYTHON='${LOCALAI_IGNORE_REQUIRES_PYTHON:-0}'
        source '${whisper_dir}/.venv/bin/activate'
        old=\$(pip show speaches 2>/dev/null | grep '^Version:' | awk '{print \$2}')
        echo \"     Current speaches version: \${old:-unknown}\"
        pip_install_pkg --upgrade audioop-lts git+https://github.com/speaches-ai/speaches.git huggingface_hub
        # The version number rarely changes between commits, and pip keeps the old
        # code when it is the same
        pip_install_pkg --force-reinstall --no-deps git+https://github.com/speaches-ai/speaches.git
        new=\$(pip show speaches 2>/dev/null | grep '^Version:' | awk '{print \$2}')
        echo \"     speaches: \${old:-unknown} → \${new} (latest source)\"
    "
    log_step "Checking if a restart is needed..."
    if [[ "$(get_tool_status_in_container "${container}" whisper)" == running* ]]; then
        log_warn "Whisper is running with the old version. Apply with: localai.sh restart ${container}:whisper"
    else
        log_info "Whisper is not running; new version will be used on next start."
    fi
    steps_end
    log_success "Whisper updated in '${container}'."
}

pull_model_whisper() {
    local container="$1"
    local model="${2:-}"
    
    if [[ -z "${model}" ]]; then
        die "Model name is required! (e.g., Systran/faster-whisper-large-v3, Systran/faster-whisper-small)"
    fi
    # The name ends up in shell commands and in an environment file
    [[ "${model}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || die "Invalid model name: '${model}'"

    local home_dir="${BASE_DIR}/${container}"
    local whisper_dir="${home_dir}/whisper"
    local user_env="${home_dir}/.whisper.user.env"
    local model_cache="${whisper_dir}/models/hub/models--${model//\//--}"

    if [[ ! -x "${whisper_dir}/.venv/bin/python" ]]; then
        die "Whisper is not installed in '${container}'. Install it first: localai.sh install ${container}:whisper"
    fi
    
    log_header "Pulling Whisper Model: ${model} → ${container}"
    steps_begin 2

    log_step "Downloading model files from HuggingFace Hub..."
    log_info "Typical sizes: small ≈ 0.5 GB, medium ≈ 1.5 GB, large-v3 ≈ 3 GB. Live progress bars follow."
    log_info "Interrupted downloads resume automatically when you re-run this command."
    container_exec "${container}" bash -c "
        set -e
        source '${whisper_dir}/.venv/bin/activate'
        export HF_HOME='${whisper_dir}/models'
        unset HF_HUB_DISABLE_PROGRESS_BARS
        if command -v hf &>/dev/null; then
            hf download '${model}'
        elif command -v huggingface-cli &>/dev/null; then
            huggingface-cli download '${model}'
        else
            echo 'ERROR: Neither hf nor huggingface-cli found in the whisper environment.' >&2
            echo 'Fix: localai.sh update ${container}:whisper' >&2
            exit 1
        fi
    "
    
    log_step "Setting '${model}' as default model..."
    touch "${user_env}"
    sed -i '/^[ \t]*export[ \t]*WHISPER_MODEL=/d' "${user_env}"
    echo "export WHISPER_MODEL=\"${model}\"" >> "${user_env}"
    steps_end

    if [[ -d "${model_cache}" ]]; then
        local size; size="$(du -sh "${model_cache}" 2>/dev/null | awk '{print $1}')" || size="?"
        log_info "Model size on disk: ${size} (${model_cache})"
    fi
    log_success "Model '${model}' downloaded and set as default for '${container}'."
    log_info    "Start the server: localai.sh start ${container}:whisper"
}

list_models_whisper() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local hub_dir="${home_dir}/whisper/models/hub"
    local user_env="${home_dir}/.whisper.user.env"

    if ! is_installed_whisper "${container}"; then
        die "Whisper is not installed in '${container}'. Install it first: localai.sh install ${container}:whisper"
    fi

    local current_model=""
    if [[ -f "${user_env}" ]]; then
        current_model="$(awk -F'=' '/^[ \t]*export[ \t]+WHISPER_MODEL=/ {gsub(/"/, "", $2); print $2}' "${user_env}" | tail -n 1)"
    fi

    log_header "Whisper Models in '${container}'"

    local -a model_dirs=()
    if [[ -d "${hub_dir}" ]]; then
        for d in "${hub_dir}"/models--*; do
            [[ -d "$d" ]] && model_dirs+=("$d")
        done
    fi

    if [[ ${#model_dirs[@]} -eq 0 ]]; then
        log_info "No downloaded Whisper models found in '${container}'."
        log_info "Pull a model using: localai.sh model pull ${container}:whisper Systran/faster-whisper-large-v3"
        return 0
    fi

    for md in "${model_dirs[@]}"; do
        local dirname; dirname="$(basename "$md")"
        local raw_name="${dirname#models--}"
        local model_name="${raw_name//--//}"
        local size; size="$(du -sh "${md}" 2>/dev/null | awk '{print $1}')" || size="?"

        if [[ -n "${current_model}" && "${model_name}" == "${current_model}" ]]; then
            printf "  ${GREEN}•${RESET} %-45s ${DIM}(%s)${RESET} ${CYAN}[default]${RESET}\n" "${model_name}" "${size}"
        else
            printf "  ${DIM}•${RESET} %-45s ${DIM}(%s)${RESET}\n" "${model_name}" "${size}"
        fi
    done
    printf "\n"
}

start_whisper() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local whisper_dir="${home_dir}/whisper"
    local pid_f; pid_f="$(pid_file "${container}" "whisper")"
    local log_f; log_f="$(service_log_file "${container}" whisper)"
    local user_env="${home_dir}/.whisper.user.env"

    local saved_model_line=""
    if [[ -f "${user_env}" ]]; then
        saved_model_line="$(grep -E '^[[:space:]]*export[[:space:]]+WHISPER_MODEL=' "${user_env}" | tail -n 1 || true)"
    fi

    local active_conf
    if active_conf="$(resolve_config_file "${container}")"; then
        extract_tool_config "${active_conf}" "whisper" > "${user_env}"
    else
        extract_tool_config "" "whisper" > "${user_env}"
    fi

    if [[ -n "${saved_model_line}" ]] && ! grep -q -E '^[[:space:]]*export[[:space:]]+WHISPER_MODEL=' "${user_env}"; then
        echo "${saved_model_line}" >> "${user_env}"
    fi

    # Read configuration values
    local target_port="8083"
    local target_model=""
    
    if [[ -f "${user_env}" ]]; then
        local env_port; env_port="$(awk -F'=' '/^[ \t]*export[ \t]+WHISPER_PORT=/ {gsub(/"/, "", $2); print $2}' "${user_env}" | tail -n 1)"
        [[ -n "${env_port}" && "${env_port}" =~ ^[0-9]+$ ]] && target_port="${env_port}"
        
        target_model="$(awk -F'=' '/^[ \t]*export[ \t]+WHISPER_MODEL=/ {gsub(/"/, "", $2); print $2}' "${user_env}" | tail -n 1)"
    fi

    if [[ -z "${target_model}" ]]; then
        log_warn "No Whisper model selected/configured for '${container}'!"
        log_info "Server will start, but you won't be able to transcribe until you download a model."
    fi

    local start_script="
        set -e
        source '${home_dir}/.whisper.env' 2>/dev/null || true
        source '${home_dir}/.whisper.user.env' 2>/dev/null || true
        source '${whisper_dir}/.venv/bin/activate'
        
        export UVICORN_HOST=\"\${WHISPER_HOST:-127.0.0.1}\"
        export UVICORN_PORT=\"\${WHISPER_PORT:-${target_port}}\"
        export WHISPER__INFERENCE_DEVICE=\"\${WHISPER_DEVICE:-\${WHISPER_DEFAULT_DEVICE}}\"
        export WHISPER__COMPUTE_TYPE=\"\${WHISPER_COMPUTE_TYPE:-\${WHISPER_DEFAULT_COMPUTE:-default}}\"
        export STT_MODEL_TTL=\"\${WHISPER_TTL:-300}\"
        if [[ -n \"${target_model}\" ]]; then
            export PRELOAD_MODELS=\"[\\\"${target_model}\\\"]\"
        else
            export PRELOAD_MODELS=\"[]\"
        fi
        
        nohup uvicorn --factory speaches.main:create_app >> '${log_f}' 2>&1 &
        echo \"\$!\" > '${pid_f}'
    "

    # Health check url is usually /health for speaches, but let's just check the root or /v1/models
    start_service_in_container "${container}" "whisper" "${target_port}" "python|uvicorn|speaches" "${start_script}" 30 "http://localhost:${target_port}/v1/models"
}

stop_whisper() {
    stop_service_in_container "$1" "whisper" 15
}

uninstall_whisper() {
    local container="$1"

    log_header "Uninstalling Whisper ← ${container}"
    run_with_spinner "Removing Whisper files" remove_app_files "${container}" whisper
    log_success "Whisper uninstalled from '${container}'."
}

transcribe_whisper() {
    local container="$1"
    local file="$2"
    shift 2

    # CLI args parse
    local lang=""
    local format="json"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --language|--lang|--format)
                [[ -n "${2:-}" ]] || die "Option '$1' requires a value."
                if [[ "$1" == "--format" ]]; then format="$2"; else lang="$2"; fi
                shift 2
                ;;
            *) die "Unknown option for transcribe: $1" ;;
        esac
    done
    case "${format}" in
        json|verbose_json|text|srt|vtt) ;;
        *) die "Unknown format: '${format}'. Choose from: json, verbose_json, text, srt, vtt" ;;
    esac

    require_installed "${container}" whisper
    local started=0
    if ! service_pid "${container}" whisper >/dev/null; then
        log_info "Whisper is currently stopped. Starting it temporarily for transcription..."
        start_whisper "${container}"
        started=1
    fi

    local rc=0
    _transcribe_request "${container}" "${file}" "${format}" "${lang}" || rc=$?
    if (( started == 1 )); then stop_whisper "${container}" || true; fi
    return "${rc}"
}

# _transcribe_request <container> <file> <format> <lang>   (the service is running)
_transcribe_request() {
    local container="$1" file="$2" format="$3" lang="$4"

    # Read after the start, which writes the current localai.conf values
    local user_env="${BASE_DIR}/${container}/.whisper.user.env" target_model="" target_port
    target_port="$(tool_port "${container}" whisper)"
    if [[ -f "${user_env}" ]]; then
        target_model="$(awk -F'=' '/^[ \t]*export[ \t]+WHISPER_MODEL=/ {gsub(/"/, "", $2); print $2}' "${user_env}" | tail -n 1)"
    fi
    if [[ -z "${target_model}" ]]; then
        log_error "No Whisper model is selected. Download one first: localai.sh model pull ${container}:whisper Systran/faster-whisper-small"
        return 1
    fi
    local base_url="http://localhost:${target_port}/v1"
    if ! curl -sf -m 5 "${base_url}/models" >/dev/null 2>&1; then
        wait_for_service "${base_url}/models" 120 whisper || return 1
    fi

    local fsize; fsize="$(du -h "${file}" 2>/dev/null | awk '{print $1}')" || fsize="?"
    log_step "Sending audio (${fsize}) to Whisper for transcription..."
    log_info "Model: ${target_model} | Format: ${format}${lang:+ | Language: ${lang}}"
    log_info "First request may take longer while the model is loaded into memory."
    # Written aside first, so a failed request does not destroy an earlier result
    local outfile="${file}.${format}" partial="${file}.${format}.part"
    # Quoted for curl, which would otherwise split names at "," and ";"
    local quoted="${file//\\/\\\\}"; quoted="${quoted//\"/\\\"}"
    local -a curl_cmd=(curl -sS --fail-with-body -X POST "${base_url}/audio/transcriptions"
                       -F "file=@\"${quoted}\""
                       --form-string "model=${target_model}"
                       --form-string "response_format=${format}"
                       -o "${partial}")
    [[ -n "${lang}" ]] && curl_cmd+=(--form-string "language=${lang}")

    if ! run_with_spinner "Transcribing $(basename "${file}")" "${curl_cmd[@]}"; then
        log_error "Transcription request failed. Server response:"
        [[ -f "${partial}" ]] && head -c 2000 "${partial}" >&2 && echo >&2
        rm -f "${partial}"
        log_info "Check server logs: localai.sh logs ${container}:whisper"
        return 1
    fi

    mv -f "${partial}" "${outfile}" || return 1
    log_success "Transcription saved to: ${outfile}"
}
