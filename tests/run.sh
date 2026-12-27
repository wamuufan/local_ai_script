#!/usr/bin/env bash
# ==============================================================================
#  tests/run.sh — behaviour tests with a fake podman command.
#  Runs on a copy in a temporary directory; real containers are never touched.
# ==============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/localai-test.XXXXXX")" || exit 1
trap 'kill $(jobs -p) 2>/dev/null; rm -rf -- "${T:?}"' EXIT

mkdir -p "$T/home" "$T/stub" "$T/proj"
cp -r "$ROOT/localai.sh" "$ROOT/localai.conf" "$ROOT/VERSION" "$ROOT/bin" "$T/proj/"
export HOME="$T/home" T PATH="$T/stub:$PATH"
unset LOCALAI_CONFIG XDG_CONFIG_HOME
C="$HOME/.local/containers/llm"
mkdir -p "$C/.run"
echo cid-1 > "$T/cid"

# Containers are "name kind" lines: ours (localai), old (distrobox) or foreign
printf 'llm ours\nold1 legacy\nmy-fedora foreign\n' > "$T/containers"
mkdir -p "$HOME/.local/containers/old1"
cat > "$T/stub/podman" <<'EOF'
#!/usr/bin/env bash
kind() { awk -v n="$1" '$1 == n { print $2 }' "$T/containers"; }
drop() { awk -v n="$1" '$1 != n' "$T/containers" > "$T/c2"; mv "$T/c2" "$T/containers"; }
case "$1" in
    ps) if [[ "$*" == *localai.managed* ]]; then awk '$2 == "ours" { print $1 }' "$T/containers"
        elif [[ "$*" != *localai.viewer* ]]; then awk '{ print $1 }' "$T/containers"; fi ;;
    container) [[ -n "$(kind "$3")" ]] ;;
    image) exit 0 ;;
    unshare) shift; exec "$@" ;;
    create)
        while [[ "$1" != "--name" ]]; do shift; done
        echo "$2 ours" >> "$T/containers"; echo "$*" > "$T/created" ;;
    rename) sed -i "s/^$2 /$3 /" "$T/containers" ;;
    rm) echo "$*" >> "$T/removed"; drop "${@: -1}" ;;
    inspect)
        k="$(kind "$4")"; [[ -n "$k" ]] || exit 1
        case "$3" in
            *Mounts*)  [[ "$k" == legacy ]] && printf 'distrobox\n%s\n' "$HOME/.local/containers/$4" || printf '\n/home/someone\n' ;;
            *managed*) [[ "$k" == ours ]] && echo true ;;
            *PidMode*) echo host ;;
            *Running*) echo true ;;
            *Status*)  echo running ;;
            *.Id*)     cat "$T/cid" ;;
        esac ;;
    exec)
        shift; root=0
        while [[ "$1" == -* ]]; do
            [[ "$1 $2" == "--env HOME=/root" ]] && root=1
            case "$1" in --user|--env|--workdir) shift 2 ;; *) shift ;; esac
        done
        shift
        # Container root only appears in the bootstrap step
        if [[ "$root" == 1 ]]; then [[ "${BOOTSTRAP_FAIL:-0}" == 0 ]]; exit; fi
        exec "$@" ;;
esac
EOF
cat > "$T/stub/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"/usr/local/bin/ollama"* ]] && rm -f "$T/stub/ollama"
echo "$*" >> "$T/sudo.log"
EOF
cat > "$T/stub/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *install.sh*) [[ "${OFFLINE:-0}" == 0 ]] || exit 6; echo 'touch "$T/ollama-downloaded"' ;;
    *transcriptions*)
        printf '%s\n' "$@" > "$T/request"
        while [[ "$1" != -o ]]; do shift; done
        echo "${REPLY_TEXT:-hello}" > "$2"; exit "${REQUEST_FAIL:-0}" ;;
    *localhost*) exit 0 ;;
    *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "ollama version is 9.9.9"\n' > "$T/stub/ollama"
cat > "$T/stub/git" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == ls-remote ]] && printf 'x\trefs/tags/v9.9.9\nx\trefs/tags/v9.10.0-rc1\nx\trefs/tags/v9.8.0\n'
EOF

# A tiny tool module with a venv, a data folder and a controllable update
cat > "$T/proj/bin/tools/demo.sh" <<'EOF'
TOOL_PORT[demo]=9999
TOOL_PATHS[demo]="demo"
TOOL_DATA[demo]="demo/data"
TOOL_VENV[demo]=demo/.venv
is_installed_demo() { [[ -f "${BASE_DIR}/$1/demo/.venv/version" ]]; }
tool_version_demo() { cat "${BASE_DIR}/$1/demo/.venv/version"; }
_demo_put() { local d="${BASE_DIR}/$1/demo/.venv"; mkdir -p "$d"; echo "$2" > "$d/v.new"; mv "$d/v.new" "$d/version"; }
install_demo() { mkdir -p "${BASE_DIR}/$1/demo/data"; [[ "${DEMO_FAIL:-0}" == 1 ]] && die "boom"; _demo_put "$1" 1.0; }
update_demo() { steps_begin 1; log_step "updating"; _demo_put "$1" 2.0; [[ "${DEMO_FAIL:-0}" == 1 ]] && die "boom"; steps_end; }
start_demo() {
    start_service_in_container "$1" demo 9999 sleep "sleep 300 >> '$(service_log_file "$1" demo)' & echo \$! > '$(pid_file "$1" demo)'" 5
}
TOOL_PACKAGES[demo]=""
stop_demo() { stop_service_in_container "$1" demo 3; }
uninstall_demo() { remove_app_files "$1" demo; }
EOF
chmod +x "$T/stub/"*

pass=0; fail=0
L() { bash "$T/proj/localai.sh" "$@" </dev/null > "$T/out" 2>&1; }
check() { # check <description> <command...>
    local d="$1"; shift
    if "$@"; then pass=$((pass + 1)); echo "  ok    $d"
    else fail=$((fail + 1)); echo "  FAIL  $d"; sed 's/^/        | /' "$T/out" | tail -n 15; fi
}
not() { ! "$@"; }
alive() { grep -qs "^State:.[^ZX]" "/proc/$1/status"; }
out() { grep -qF -- "$1" "$T/out"; }

echo "Uninstall keeps user data, --purge asks first"
mkdir -p "$C"/comfyui/{.git,.venv,models/checkpoints,output,custom_nodes/x,user} "$C/.openwebui/"{data,.venv/bin} "$C/.ollama/models"
touch "$C/comfyui/"{main.py,models/checkpoints/a.safetensors,output/i.png,user/wf.json} "$C/.comfyui.env" \
      "$C/.openwebui/data/webui.db" "$C/.webui_secret_key" "$C/.ollama/"{ollama.env,models/blob}
install -m 755 /dev/null "$C/.openwebui/.venv/bin/open-webui"
L uninstall llm:all
check "models kept"               test -f "$C/comfyui/models/checkpoints/a.safetensors"
check "outputs and workflows kept" test -f "$C/comfyui/output/i.png" -a -f "$C/comfyui/user/wf.json"
check "chat database kept"        test -f "$C/.openwebui/data/webui.db" -a -f "$C/.webui_secret_key"
check "ollama models kept"        test -f "$C/.ollama/models/blob"
check "application files removed" test ! -e "$C/comfyui/main.py" -a ! -e "$C/comfyui/.git" -a ! -e "$C/.openwebui/.venv" -a ! -e "$C/.ollama/ollama.env"
check "ollama libraries removed"  grep -q '/usr/local/lib/ollama' "$T/sudo.log"
L list; check "nothing listed afterwards" out "Nothing installed yet"
L uninstall --purge llm:all
check "--purge without an answer deletes nothing" test -f "$C/.openwebui/data/webui.db"
L uninstall llm:all --purge -y
check "--purge -y deletes the data" test ! -e "$C/comfyui" -a ! -e "$C/.openwebui" -a ! -e "$C/.ollama"

echo "Stop never kills a process that is not ours"
sleep 300 & victim=$!
echo "$victim" > "$C/.run/demo.pid"
L stop llm:demo;            check "old PID file, unrelated process" alive "$victim"
echo "$victim" > "$C/.run/demo.pid"; echo "other-boot 1" > "$C/.run/demo.id"
L stop llm:demo;            check "reused PID after a reboot"       alive "$victim"

echo "Start / stop"
L install llm:demo;         check "install recorded" grep -q '^status=installed' "$C/.localai/state/demo"
L start llm:demo;           check "starts" out "demo started"
pid="$(cat "$C/.run/demo.pid" 2>/dev/null)"
L status llm:demo;          check "reported running" out "running (PID $pid)"
L start llm:demo;           check "no double start" out "already running"
L rollback llm:demo -y;     check "rollback refuses without a snapshot" out "No previous version"
L stop llm:demo;            check "stops its own process" not alive "$pid"

echo "Links that lead out of the container"
mkdir -p "$T/outside" "$C/demo/data/real"; ln -s "$C/demo/data/real" "$C/demo/data/inside"
L start llm:demo; L stop llm:demo
L start llm:demo;           check "no warning for links inside" not out "lead outside"
L stop llm:demo; ln -s "$T/outside" "$C/demo/data/models"
L start llm:demo;           check "outside link is reported" out "demo/data/models -> $T/outside"
check "inside link is not"  not out "data/inside ->"
check "and the tool still starts" out "demo started"
L stop llm:demo; rm "$C/demo/data/models" "$C/demo/data/inside"

echo "Updates"
export DEMO_FAIL=1
L update llm:demo;          check "failed update is undone" grep -q 1.0 "$C/demo/.venv/version"
check "and stays usable"    grep -q '^status=installed' "$C/.localai/state/demo"
export DEMO_FAIL=0
L update llm:demo;          check "update works" grep -q 2.0 "$C/demo/.venv/version"
L rollback llm:demo -y;     check "rollback" grep -q 1.0 "$C/demo/.venv/version"
L rollback -y llm:demo;     check "rollback of the rollback" grep -q 2.0 "$C/demo/.venv/version"
sed -i 's/^status=.*/status=updating/' "$C/.localai/state/demo"
L update llm:demo;          check "recovers from a crash mid-update" out "previous version (1.0) was restored"

check "logs are linked into log/" test -L "$T/proj/log/llm" -a -e "$T/proj/log/llm/demo.log"

echo "Unfinished installs"
L uninstall llm:demo --purge -y
DEMO_FAIL=1 L install llm:demo; L status
check "shown as incomplete" out "[incomplete]"
L start llm:demo;           check "cannot be started" out "partly installed"
check "lock released"       test ! -e "$C/.container.lock.d"
mkdir "$C/.container.lock.d"; echo 999999999 > "$C/.container.lock.d/pid"
L install llm:demo;         check "stale lock ignored, reinstall repairs" grep -q '^status=installed' "$C/.localai/state/demo"

echo "Ollama"
printf '#!/usr/bin/env bash\necho "ollama version is 9.9.9"\n' > "$T/stub/ollama"; chmod +x "$T/stub/ollama"
mkdir -p "$C/.ollama/models"; touch "$C/.ollama/ollama.env"
L update llm:ollama;        check "no download when current" test ! -e "$T/ollama-downloaded"
L update --force llm:ollama; check "--force downloads" test -e "$T/ollama-downloaded"
OFFLINE=1 L update --force llm:ollama
check "a failed download is not called a success" out "could not be downloaded"
check "and leaves Ollama usable" grep -q '^status=installed' "$C/.localai/state/ollama"
check "no MLX engine unless asked for" not grep -q mlx "$T/sudo.log"
L install --with-mlx llm:demo; check "--with-mlx is refused for other tools" out "only applies to ollama"
sed -i 's/^_install_ollama_mlx() {/_install_ollama_mlx() { echo mlx >> "$T\/mlx"; return "${MLX_FAIL:-0}";/; s/container_has_gpu "${container}"/true/' "$T/proj/bin/tools/ollama.sh"
MLX_FAIL=1 L install --with-mlx llm:ollama
check "failed engine download is reported" out "Could not install the MLX engine"
L install --with-mlx llm:ollama; check "engine added to an existing Ollama" test -e "$C/.ollama/with-mlx" -a "$(wc -l < "$T/mlx")" = 2
L update --force llm:ollama; check "an update puts the engine back" test "$(wc -l < "$T/mlx")" = 3
MLX_FAIL=1 L update --force llm:ollama
check "Ollama stays usable if that fails" grep -q '^status=installed' "$C/.localai/state/ollama"
echo cid-2 > "$T/cid"
L status llm:ollama;        check "noticed when the container was re-created" out "partly installed"

echo "Transcription"
mkdir -p "$C/whisper/.venv/bin" "$C/whisper/.venv/lib/python3.14/site-packages/speaches-0.1.0.dist-info"
touch "$C/whisper/.venv/bin/activate"
printf '#!/usr/bin/env bash\nexec sleep 300\n' > "$T/stub/uvicorn"; chmod +x "$T/stub/uvicorn"
audio="$T/a, b;\"c\".mp3"; touch "$audio"
L transcribe llm:whisper "$audio";            check "refused without a model" out "No Whisper model is selected"
echo 'export WHISPER_MODEL="org/small"' > "$C/.whisper.user.env"
L transcribe llm:whisper "$audio" --format text
check "result saved"                          grep -q hello "$audio.text"
check "special characters in the file name are quoted" grep -qF 'file=@"'"$T"'/a, b;\"c\".mp3"' "$T/request"
check "the temporary server is stopped again" test ! -e "$C/.run/whisper.pid"
REQUEST_FAIL=22 REPLY_TEXT=oops L transcribe llm:whisper "$audio" --format text
check "a failure is reported"                 out "oops"
check "and keeps the earlier result"          grep -q hello "$audio.text"
L transcribe llm:whisper "$audio" --lang;     check "option without a value" out "requires a value"
L model pull llm:whisper "x'; touch $T/pwned; '"; check "bad model names rejected" out "Invalid model name"

echo "ComfyUI without a GPU"
mkdir -p "$C/comfyui/.venv/bin"; touch "$C/comfyui/main.py" "$C/comfyui/.venv/bin/activate"
printf 'export COMFYUI_DIR="%s"\nexport COMFYUI_VENV="%s"\n' "$C/comfyui" "$C/comfyui/.venv" > "$C/.comfyui.env"
printf '#!/usr/bin/env bash\necho "$*" > "$T/python-args"\nexec sleep 300\n' > "$C/comfyui/python3"; chmod +x "$C/comfyui/python3"
echo "PATH=\"$C/comfyui:\$PATH\"" > "$C/comfyui/.venv/bin/activate"
printf '#!/usr/bin/env bash\n[[ "${HAS_GPU:-0}" == 1 ]]\n' > "$T/stub/nvidia-smi"; chmod +x "$T/stub/nvidia-smi"
cp "$T/proj/localai.conf" "$T/fast.conf"; sed -i 's/^MEMORY_STRATEGY=.*/MEMORY_STRATEGY=high_performance_pinned/' "$T/fast.conf"
L -c "$T/fast.conf" start llm:comfyui; L stop llm:comfyui
check "uses --cpu and drops --highvram" grep -q -- '--cpu --preview-method auto$' "$T/python-args"
HAS_GPU=1 L -c "$T/fast.conf" start llm:comfyui; L stop llm:comfyui
check "arguments are untouched with a GPU" grep -q -- '8188 --highvram --preview-method auto$' "$T/python-args"
rm -rf "$T/stub/nvidia-smi" "$C/comfyui" "$C/whisper" "$C/.comfyui.env"

echo "Locks"
L_LOCK='SCRIPT_DIR="$1"; set -- ; source <(sed "/^trap /d; /^main \"/d; /^SCRIPT_DIR=/d" "$SCRIPT_DIR/localai.sh"); _acquire_container_lock llm; _release_container_lock llm; mkdir "$HOME/.local/containers/llm/.container.lock.d"; echo 1 > "$HOME/.local/containers/llm/.container.lock.d/pid"; _release_all_locks'
bash -c "$L_LOCK" _ "$T/proj" > "$T/out" 2>&1
check "someone else's lock is left alone" test -d "$C/.container.lock.d"
rm -rf "$C/.container.lock.d"
L install llm:demo,all; check "'all' is refused before anything is installed" out "not supported for install"

echo "Containers"
L container rm my-fedora -y; check "foreign container is not removed" test ! -e "$T/removed"
L status;                    check "foreign container is not listed" not out my-fedora
check "Distrobox container is pointed to migrate" out "container migrate old1"
L container new ../x;        check "bad names rejected" out "Invalid container name"
BOOTSTRAP_FAIL=1 L container new fresh
check "failed creation leaves nothing behind" not grep -q '^fresh ' "$T/containers"
L container new fresh;       check "creation works" grep -q '^fresh ours' "$T/containers"
check "only its own home is shared" test "$(grep -o -- '--volume' "$T/created" | wc -l)" = 1
apps="$HOME/.local/share/applications"; mkdir -p "$apps"
touch "$apps/localai-fresh-demo.desktop" "$apps/localai-fresh-2-demo.desktop"
L container rm fresh -y
check "its launchers are removed" test ! -e "$apps/localai-fresh-demo.desktop"
check "launchers of similarly named containers stay" test -e "$apps/localai-fresh-2-demo.desktop"
mkdir -p "$HOME/.local/containers/fresh/.localai/state"
echo status=installed > "$HOME/.local/containers/fresh/.localai/state/ollama"
L container new fresh;       check "says what to install again" out "localai.sh install fresh:ollama"
L container rm fresh -y --purge; check "--purge deletes the home" test ! -e "$HOME/.local/containers/fresh"

echo "Migration from Distrobox"
echo keep > "$HOME/.local/containers/old1/file"
L start old1:demo;           check "old containers are not started" out "container migrate old1"
BOOTSTRAP_FAIL=1 L container migrate old1 -y
check "failed migration puts the old one back" grep -q '^old1 legacy' "$T/containers"
check "lock released"        test ! -e "$HOME/.local/containers/old1/.container.lock.d"
# A service running in the old container used to abort the migration
sleep 300 & old_service=$!
mkdir -p "$HOME/.local/containers/old1/.run"
echo "$old_service" > "$HOME/.local/containers/old1/.run/demo.pid"
sed -i 's/^TOOL_PORT\[demo\]=9999/&\nTOOL_PROC[demo]="sleep"/' "$T/proj/bin/tools/demo.sh"
L container migrate old1 -y
check "running service stopped"  not alive "$old_service"
check "migrated"             grep -q '^old1 ours' "$T/containers"
check "old one kept aside"   grep -q '^old1-distrobox-old legacy' "$T/containers"
check "data untouched"       grep -q keep "$HOME/.local/containers/old1/file"

echo "Questions"
ask() { ( SCRIPT_DIR="$T/proj"; source "$T/proj/bin/common.sh"; confirm "Go?" ) <<< "$1" > "$T/out" 2>&1; }
check "y means yes"          ask y
check "Enter means no"       not ask ""
check "garbage is asked again, not taken as an answer" ask $'./localai.sh open xy\ny'
if command -v python3 >/dev/null; then
    check "input pasted before the question is ignored" python3 - "$T/proj" <<'PY'
import os, pty, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", 'SCRIPT_DIR="$1"; source "$1/bin/common.sh"; sleep 0.5; confirm "Go?"', "_", sys.argv[1]])
os.write(fd, b"./localai.sh open vision:comfyui")
time.sleep(1.5)
os.write(fd, b"y\r")
try:
    while os.read(fd, 1024): pass
except OSError:
    pass
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
fi

echo "Options and configuration"
sed -i 's/^install_comfyui() {/install_comfyui() { echo "MGR=$LOCALAI_NO_COMFYUI_MANAGER"; exit 0;/' "$T/proj/bin/tools/comfyui.sh"
L install llm:comfyui --no-install-comfyui-manager; check "flag after the target" out "MGR=1"
check "nothing listens on 0.0.0.0" not grep -rqE '=0\.0\.0\.0|:-0\.0\.0\.0' "$T/proj/localai.conf" "$T/proj/bin"
conf() { ( SCRIPT_DIR="$T/proj"; source "$T/proj/bin/common.sh"; source "$T/proj/bin/config.sh"; extract_tool_config "$T/proj/localai.conf" "$1" ); }
sed -i 's/^MEMORY_STRATEGY=.*/MEMORY_STRATEGY=high_performance_pinned/' "$T/proj/localai.conf"
conf ollama > "$T/out"; check "editing MEMORY_STRATEGY by hand works" out 'OLLAMA_KEEP_ALIVE="-1"'
L config profile balanced;   conf ollama > "$T/out"; check "config profile works" out 'OLLAMA_KEEP_ALIVE="5m"'
sed -i 's/^\[ollama\]/[ollama]\nOLLAMA_KEEP_ALIVE=7m/' "$T/proj/localai.conf"
printf '[ollama]\r\nOLLAMA_HOST=127.0.0.1:1234\r\n' > "$T/crlf.conf"
( SCRIPT_DIR="$T/proj"; source "$T/proj/bin/common.sh"; source "$T/proj/bin/config.sh"; extract_tool_config "$T/crlf.conf" ollama ) > "$T/out"
check "files with Windows line endings work" out '127.0.0.1:1234"'
LOCALAI_CONFIG=/nonexistent L config show; check "missing LOCALAI_CONFIG is reported" out "missing file"
L config show;               check "overrides are reported" out "[ollama] OLLAMA_KEEP_ALIVE=7m"
L help;                      check "new tools appear in help" out "demo"
L info llm:demo;             check "info" out "Version:"

echo "Launch from the application menu"
printf '#!/usr/bin/env bash\necho "$*" >> "$T/notified"\n' > "$T/stub/notify-send"; chmod +x "$T/stub/notify-send"
DISPLAY=:0 L open llm:nothing
check "errors are shown as a notification" grep -q "Unknown tool\|nothing" "$T/notified"
check "and kept in log/open.log" grep -q nothing "$T/proj/log/open.log"

echo "Deletion guard"
guard() { ( SCRIPT_DIR="$T/proj"; source "$T/proj/bin/common.sh"; source "$T/proj/bin/state.sh"; remove_inside "$@" ) > "$T/out" 2>&1; }
for bad in "" "." ".." "../other" "a/../../b" "/etc"; do check "refuses '$bad'" not guard llm "$bad"; done
check "refuses an empty container name" not guard "" demo

echo; echo "${pass} passed, ${fail} failed"
(( fail == 0 ))
