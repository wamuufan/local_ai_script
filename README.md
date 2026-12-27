# localai.sh

> **Local AI Environment Manager** — A modular Bash tool suite for spinning up isolated, modular AI development and runtime environments using [Podman](https://podman.io/).

[![License: BSD 2-Clause](https://img.shields.io/badge/License-BSD%202--Clause-blue.svg)](https://opensource.org/licenses/BSD-2-Clause)
![Shell: Bash](https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnubash&logoColor=white)
![Requires: Podman](https://img.shields.io/badge/Requires-Podman-892CA0?logo=podman&logoColor=white)

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Command Reference](#command-reference)
  - [Global Options](#global-options)
  - [doctor](#doctor)
  - [container new](#container-new)
  - [container migrate](#container-migrate)
  - [container list](#container-list)
  - [container rm](#container-rm)
  - [install](#install)
  - [uninstall](#uninstall)
  - [update](#update)
  - [list, info, outdated](#list-info-outdated)
  - [rollback](#rollback)
  - [start](#start)
  - [stop](#stop)
  - [restart](#restart)
  - [status](#status)
  - [logs](#logs)
  - [open](#open)
  - [shell](#shell)
  - [model](#model)
  - [transcribe](#transcribe)
  - [config](#config)
  - [memory](#memory)
- [Configuration & Memory Profiles](#configuration--memory-profiles)
- [File System Layout](#file-system-layout)
- [Data Persistence](#data-persistence)
- [Supported Tools](#supported-tools)
  - [Ollama](#ollama)
  - [ComfyUI](#comfyui)
  - [Open WebUI](#open-webui)
  - [IOPaint](#iopaint)
  - [Whisper (Speaches / faster-whisper)](#whisper-speaches--faster-whisper)
  - [Native Viewer (WebKitGTK)](#native-viewer-webkitgtk)
- [Adding New Tools](#adding-new-tools)
- [Security Notes](#security-notes)
- [License](#license)

---

## Overview

`localai.sh` is a modular Bash environment management tool that lets you create separate AI workspaces on your local machine. Each workspace is a rootless Podman container built on **Ubuntu 26.04** with its own home directory, keeping your host system clean and your AI projects reproducible.

Containers get access to the NVIDIA GPU if there is one (unless created with `--cpu-only`). Model files, outputs, logs, and virtual environments are stored in a dedicated directory that **survives container deletion**.

---

## Features

- 🗂️ **Modular architecture** — clean separation of core dispatcher, container managers, and tool modules in `bin/`
- 📁 **Separate home directories** — each container gets its own `~/.local/containers/<name>/`
- ↩️ **Safe updates** — a failed update of a Python based tool is undone automatically; `rollback` returns to the previous version
- 🔌 **Modular tool system** — add new AI tools by dropping one file into `bin/tools/`
- 🔁 **Idempotent operations** — safe to re-run install commands multiple times
- 🚦 **PID-based service control** — start/stop with double-start prevention and graceful shutdown
- 🎨 **Coloured terminal output** — INFO, SUCCESS, WARN, ERROR levels with TTY detection
- 🛡️ **Strict error handling** — `set -euo pipefail` throughout
- 💾 **Persistent data** — `container rm` and `uninstall` keep models, chats and outputs unless you add `--purge`
- 🖥️ **NVIDIA GPU access** — through CDI, checked before a container is created

---

## Requirements

### Required

| Dependency | Purpose | Install |
|---|---|---|
| `podman` | Container runtime | `sudo apt install podman` |
| `bash` ≥ 4.4 | Script runtime | Pre-installed on most Linux distros |
| `curl` | Downloading installers | `sudo apt install curl` |
| `git` | Cloning repositories | `sudo apt install git` |

### Optional

| Dependency | Purpose |
|---|---|
| `nvidia-smi` | GPU passthrough & CUDA detection |
| `nvidia-ctk` | GPU access (package `nvidia-container-toolkit`); the GPU description in `~/.config/cdi/nvidia.yaml` is refreshed automatically |
| `nvcc` | Only reported by `doctor`; containers do not use the host's CUDA toolkit |

> Run `localai.sh doctor` to automatically check all dependencies.

---

## Installation

```bash
# 1. Clone or download the script
git clone https://github.com/wamuufan/localai.sh.git
cd localai.sh

# 2. Make it executable
chmod +x localai.sh

# 3. (Optional) Put it on your PATH
sudo ln -s "$(pwd)/localai.sh" /usr/local/bin/localai.sh

# 4. Verify your system is ready
./localai.sh doctor
```

---

## Quick Start

```bash
# Check dependencies
localai.sh doctor

# Create an isolated container for Ollama
localai.sh container new ollama-box

# Install Ollama inside it
localai.sh install ollama-box:ollama

# Start the Ollama API server in the background
localai.sh start ollama-box:ollama

# Enter the container and pull a model
localai.sh shell ollama-box
# Inside the container:
#   ollama pull llama3.2
#   ollama run llama3.2

# Stop the server when done
localai.sh stop ollama-box:ollama
```

```bash
# Create a separate container for ComfyUI
localai.sh container new image-gen

# Install ComfyUI (clones repo, creates venv, installs PyTorch)
localai.sh install image-gen:comfyui

# Start the web UI on http://localhost:8188
localai.sh start image-gen:comfyui
```

---

## Command Reference

### Global Options

The following flags can precede any command:

- `-v`, `--verbose` : Show debug messages.
- `-c <file>`, `--config <file>` : Specify a custom configuration file path (defaults to auto-detecting `localai.conf`).

```bash
localai.sh -v status
localai.sh -c /path/to/custom.conf start my-ai-lab:all
```

---

### `doctor`

Checks all required and optional host dependencies and reports their status.

```bash
localai.sh doctor
```

**Checks performed:**
- `podman`, `git`, `curl` (required)
- Rootless Podman works
- `nvidia-smi`, `nvidia-ctk`, `nvcc` (optional, for GPU workloads), GPU device and description
- Base directory `~/.local/containers/` and free disk space
- Total number of existing containers

---

### `container new`

Creates a new Ubuntu 26.04 container with its own home directory and, if there is one, access to the NVIDIA GPU.

```bash
localai.sh container new <name> [--cpu-only]
```

**What it does:**
1. Checks that containers can reach the GPU (skipped with `--cpu-only`)
2. Creates the container; `~/.local/containers/<name>/` is the only host folder it can see
3. Installs base packages: `python3`, `git`, `curl`, `build-essential`, etc.

Podman older than 5.2 only reads GPU descriptions from `/etc/cdi`. If yours does, the command prints the one-time `sudo` line that is needed.

---

### `container migrate`

Converts a container made by an older, Distrobox based version.

```bash
localai.sh container migrate <name> [-y] [--cpu-only]
```

Models, chats and Python environments are reused in place; system packages and Ollama are installed again. The old container is renamed to `<name>-distrobox-old` and kept until you delete it with `podman rm <name>-distrobox-old`. If anything fails, it is put back. Packages you had installed by hand with `apt` are listed at the end so you can add them again.

Unlike Distrobox, the new container cannot see the rest of your home directory. Links that lead out of `~/.local/containers/<name>/` (such as a models folder kept elsewhere) are therefore broken inside it; `migrate` and `start` list them. Move the real folder into the container's home and leave a link at its old place.

---

### `container list`

Lists the containers made by `localai.sh`.

```bash
localai.sh container list
```

**Output columns:** `NAME`, `STATUS`, `GPU`, `SIZE`, `DATA DIR`

---

### `container rm`

Removes a container. The data directory is kept unless you add `--purge`. Containers that were not created by `localai.sh` are refused.

```bash
localai.sh container rm <name> [-y] [--purge]
```

> ⚠️ You will be prompted for confirmation before removal.

To restore a removed container while reusing existing data:
```bash
localai.sh container new <name>   # data in ~/.local/containers/<name>/ is reused automatically
```

Python based tools work again right away. Ollama lives outside the home directory, so run `install <name>:ollama` once more; its models are kept.

---

### `install`

Installs a supported AI tool inside an existing container. All install functions are **idempotent** — re-running them is safe.

```bash
localai.sh install [--with-mlx] [--no-install-comfyui-manager] [--ignore-requires-python] <container>:<tool1,tool2,...> [<container2>:<tool3,...>]
```

> ℹ️ Note: The `all` target is not supported for `install`. Explicit tool names must be specified.

**Options:**
- `--with-mlx`: Add Ollama's MLX engine, which runs NVFP4 models (see [Ollama](#ollama)). Also works on an existing Ollama.
- `--no-install-comfyui-manager` / `--no-manager`: Skip automatic ComfyUI-Manager extension installation when installing ComfyUI.
- `--ignore-requires-python`: Explicitly instruct `pip` to ignore `Requires-Python` package version constraints. Note that `localai.sh` also includes an **automatic fallback mechanism**: if a standard `pip install` fails due to strict `Requires-Python` upper bounds (such as `<3.13` on Ubuntu 26.04 running Python 3.14+), it automatically retries with `--ignore-requires-python`.

**Supported tools:** `ollama`, `comfyui`, `openwebui`, `iopaint`, `whisper`, `viewer`

**Examples:**
```bash
localai.sh install my-ai-lab:ollama
localai.sh install --with-mlx my-ai-lab:ollama
localai.sh install image-gen:comfyui
localai.sh install image-gen:comfyui --no-install-comfyui-manager
localai.sh install speech:whisper --ignore-requires-python
```

---

### `uninstall`

Removes tool(s) but keeps everything you made or downloaded: models, chats, workflows, generated files. Reinstalling picks the data up again.

```bash
localai.sh uninstall <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
localai.sh uninstall --purge [-y] <container>:<tool>   # delete the data too
```

`--purge` lists every folder with its size and asks before deleting; `-y` skips the question.

| Tool | Kept without `--purge` |
|---|---|
| `ollama` | `.ollama/models`, key pair |
| `comfyui` | `models`, `output`, `input`, `custom_nodes`, `user`, `extra_model_paths.yaml` |
| `openwebui` | `.openwebui/data` (chat database), secret key |
| `iopaint` | `iopaint/models` |
| `whisper` | `whisper/models`, selected model |

---

### `update`

Updates installed tool(s) to their latest release or commit inside the container. Supports the `<container>:all` shortcut to update all installed services.

```bash
localai.sh update [--force] [--ignore-requires-python] <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

**Options:**
- `--force`: Update even if the latest version is already installed (only Ollama is skipped otherwise).
- `--ignore-requires-python`: Explicitly instruct `pip` to ignore `Requires-Python` version constraints during tool upgrades. (Automatic fallback to `--ignore-requires-python` is also triggered if a standard pip update fails due to Python version limits).

**What it does per tool:**
- **Ollama**: Runs the official installer, only if a newer version exists (`--force` runs it anyway). The NVFP4 engine is updated with it if you installed it.
- **ComfyUI**: Performs `git pull --ff-only` for ComfyUI (and ComfyUI-Manager if installed) and syncs requirements via `pip install -r requirements.txt`.
- **Open WebUI**: Upgrades the package and its dependencies, then checks that none is missing.
- **IOPaint**: Runs `pip install --upgrade iopaint` inside its virtual environment.
- **Whisper**: Installs the latest `speaches` source from GitHub and upgrades its dependencies.

**Examples:**
```bash
localai.sh update my-ai-lab:ollama
localai.sh update image-gen:comfyui
localai.sh update my-ai-lab:ollama,openwebui
localai.sh update my-ai-lab:all
localai.sh update --ignore-requires-python speech:whisper
```

---

### `list`, `info`, `outdated`

```bash
localai.sh list                        # installed tools: version, state, last update
localai.sh info comfyui                # port, data folders
localai.sh info image-gen:comfyui      # plus state, version, previous version, data size
localai.sh outdated                    # tools with a newer upstream version
```

A tool whose installation did not finish is shown as `incomplete`; running `install` again repairs it.

---

### `rollback`

Returns a Python based tool (`comfyui`, `openwebui`, `iopaint`, `whisper`) to the version before its last update. Running it again undoes the rollback.

```bash
localai.sh stop my-ai-lab:openwebui
localai.sh rollback my-ai-lab:openwebui
```

The chat database of Open WebUI is not rolled back, so an older version may refuse to start if a newer one has already upgraded it. Ollama has no rollback.

---

### `start`

Starts a tool's service in the **background** inside the container. Uses PID files to prevent double-starting. Supports the `<container>:all` shortcut to start all installed tools.

```bash
localai.sh start <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

**Examples:**
```bash
localai.sh start my-ai-lab:ollama    # API available at http://localhost:11434
localai.sh start image-gen:comfyui   # Web UI available at http://localhost:8188
localai.sh start speech:whisper      # STT server available at http://localhost:8083
localai.sh start my-ai-lab:all       # Starts all installed tools in container
```

Logs are at `log/<container>/<tool>.log` (a link to `~/.local/containers/<container>/.logs/`).

---

### `stop`

Gracefully stops running service(s) using SIGTERM, then SIGKILL if it does not exit within the timeout. Supports the `<container>:all` shortcut to stop all installed tools.

```bash
localai.sh stop <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

| Tool | Graceful timeout |
|---|---|
| `ollama` | 10 seconds |
| `comfyui` | 15 seconds |
| `openwebui` | 15 seconds |
| `iopaint` | 15 seconds |
| `whisper` | 15 seconds |

**Examples:**
```bash
localai.sh stop my-ai-lab:ollama
localai.sh stop my-ai-lab:all
```

---

### `restart`

Restarts service(s) by executing a graceful stop followed by a start. Supports the `<container>:all` shortcut.

```bash
localai.sh restart <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

**Examples:**
```bash
localai.sh restart my-ai-lab:ollama
localai.sh restart my-ai-lab:all
```

---

### `status`

Displays whether services are running (with PID), stopped or incompletely installed. For memory usage see [memory](#memory). If invoked without arguments, prints a tree of all containers and tools. Supports `<container>:all`.

```bash
# Tree view of all containers and services:
localai.sh status

# Target specific container tools or all:
localai.sh status <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

**Examples:**
```bash
localai.sh status
localai.sh status my-ai-lab:ollama
localai.sh status my-ai-lab:all
```

---

### `logs`

Follows or views stdout/stderr runtime logs for services. Supports the `<container>:all` shortcut to stream logs from all installed tools in the container simultaneously.

```bash
localai.sh logs [-n <lines>] [--no-follow] <container>:<tool1,tool2,...|all> [<container2>:<tool3,...>]
```

**Flags:**
- `-n <lines>`, `--lines <lines>`: Number of lines to show (default: `100`).
- `--no-follow`, `--no-tail`: View the last lines without streaming live updates (`tail -f`).

**Examples:**
```bash
localai.sh logs my-ai-lab:ollama
localai.sh logs -n 50 --no-follow image-gen:comfyui
localai.sh logs speech:whisper
localai.sh logs my-ai-lab:all
```

---

### `open`

Opens a tool's user interface inside an **ultra-lightweight native WebKitGTK window** (~45 MB RAM) from a small container of its own.

- **No address bar**, navigation buttons, or browser bloat.
- **No shortcut hijacking**: `Ctrl+S` passes directly to the web app (e.g. saving ComfyUI workflows without triggering browser "Save Page As" dialogs).
- **Auto-starts service**: If the tool is installed but stopped, `localai.sh open` starts it first.
- **Auto-installs viewer**: If the viewer component is not yet present in the container, it installs it automatically.

```bash
localai.sh open <container>:<tool>
# or custom port / URL:
localai.sh open <container> <port|url>
```

**Examples:**
```bash
localai.sh open image-gen:comfyui    # Opens ComfyUI at http://localhost:8188
localai.sh open my-ai-lab:openwebui  # Opens Open WebUI at http://localhost:8080
localai.sh open image-gen:iopaint    # Opens IOPaint at http://localhost:8082
localai.sh open image-gen 8188       # Opens custom port on localhost
```

---

### `shell`

Opens an interactive shell inside the specified container.

```bash
localai.sh shell <container>
```

Type `exit` to return to the host shell.

---

### `model`

Manages models for supported tools (such as Ollama and Whisper).

- **Pulling a model:**
  ```bash
  localai.sh model pull <container>:<tool> <model_name>
  ```
- **Listing models:**
  ```bash
  localai.sh model list <container>:<tool>
  ```

**Examples:**
```bash
# Pull and list models with Ollama:
localai.sh model pull my-ai-lab:ollama llama3.2
localai.sh model list my-ai-lab:ollama

# Download a model for Whisper (from HuggingFace Hub) and set as default:
localai.sh model pull speech:whisper Systran/faster-whisper-large-v3
localai.sh model pull speech:whisper Systran/faster-whisper-small

# List downloaded Whisper models in a container:
localai.sh model list speech:whisper
```

---

### `transcribe`

Transcribes audio files into text using the Whisper (Speaches) service inside a container. If the Whisper service is currently stopped, it is started for the request and stopped again afterwards. A model has to be downloaded first (`localai.sh model pull`).

```bash
localai.sh transcribe <container>:whisper <audio_file> [--lang <lang>] [--format <format>]
```

**Options:**
- `--lang <lang>` (or `--language <lang>`): Spoken language code (e.g., `en`, `tr`, `de`, `fr`). Defaults to auto-detection.
- `--format <format>`: Output format: `json`, `verbose_json`, `text`, `srt` or `vtt`. Default: `json`. The transcription output is written to `<audio_file>.<format>`.

**Examples:**
```bash
# Basic transcription (saves output to speech.wav.json):
localai.sh transcribe speech:whisper /path/to/speech.wav

# Specify Turkish language and text output (saves to interview.mp3.text):
localai.sh transcribe speech:whisper ~/interview.mp3 --lang tr --format text

# Generate SRT subtitles:
localai.sh transcribe speech:whisper podcast.m4a --format srt
```

---

### `config`

Displays the active `localai.conf` path and memory strategy, or switches the global memory profile in place.

```bash
# Show active configuration file and memory strategy
localai.sh config
localai.sh config show

# Switch global memory profile (updates localai.conf safely)
localai.sh config profile <aggressive|balanced|performance>
```

---

### `memory`

Monitors and aggressively manages RAM, Swap, NVIDIA GPU VRAM, and AI process allocations.

```bash
# Check host & container memory usage and active profile
localai.sh memory status [<container>]

# Reclaim VRAM, evict idle models, purge shared memory, and sync caches
localai.sh memory clean [<container>] [--all|--vram|--ram|--cache]
```

**Actions performed by `memory clean`:**
- **VRAM Eviction**: Dispatches API eviction calls (`keep_alive: 0`) to running Ollama instances and triggers model unload in ComfyUI.
- **Shared Memory Cleanup**: Removes PyTorch segments (`/dev/shm/torch_*`) whose process no longer exists.
- **Filesystem & Page Cache Sync**: Executes system `sync` and flushes cache if permitted.

---

## File System Layout

```
~/.local/containers/
├── <container-name>/               # Isolated home directory (persists after container removal)
│   ├── .run/                       # Runtime process PID tracking
│   │   ├── ollama.pid              # PID file for the Ollama service
│   │   ├── comfyui.pid             # PID file for the ComfyUI service
│   │   ├── openwebui.pid           # PID file for Open WebUI
│   │   ├── iopaint.pid             # PID file for IOPaint
│   │   └── whisper.pid             # PID file for Whisper (Speaches)
│   │
│   ├── .ollama/
│   │   └── models/                 # Downloaded Ollama models (persistent)
│   │
│   ├── .openwebui/
│   │   ├── .venv/                  # Python virtual environment (Ubuntu 26.04 python3-venv)
│   │   └── data/                   # User data and configurations
│   │
│   ├── comfyui/
│   │   ├── .venv/                  # Python virtual environment
│   │   ├── models/
│   │   │   ├── checkpoints/        # Stable Diffusion checkpoints
│   │   │   ├── loras/
│   │   │   ├── vae/
│   │   │   ├── controlnet/
│   │   │   └── clip/
│   │   ├── output/                 # Generated images
│   │   ├── input/                  # Input images
│   │   └── custom_nodes/           # ComfyUI extensions
│   │
│   ├── iopaint/
│   │   ├── .venv/                  # Python virtual environment (Ubuntu 26.04 python3-venv)
│   │   └── models/                 # Downloaded inpainting models
│   │
│   ├── whisper/
│   │   ├── .venv/                  # Python virtual environment (Ubuntu 26.04 python3-venv)
│   │   └── models/                 # Downloaded HuggingFace STT models
│   │
│   ├── .logs/                      # Service logs (log/<container> links here)
│   ├── .localai/state/             # Install records: version, state, previous version
│   ├── .<tool>.env                 # Generated at install (Ollama: .ollama/ollama.env)
│   └── .<tool>.user.env            # Generated from localai.conf at every start (Ollama: .ollama/user.env)
│
<project-root>/
├── localai.conf                    # Unified configuration & memory profile
└── log/
    ├── <container>/                # Link to the container's .logs/ directory
    │   ├── ollama.log
    │   ├── comfyui.log
    │   ├── openwebui.log
    │   ├── iopaint.log
    │   └── whisper.log
    └── localai_YYYY-MM-DD.jsonl    # Host audit & structured execution logs
```

---

## Data Persistence

> **Your data is safe.** `localai.sh container rm` never touches `~/.local/containers/<name>/` unless the `-p` / `--purge` flag is provided.

This means:
- Downloaded AI models survive container deletion
- Python virtual environments survive container deletion
- System packages and the Ollama program do not: `container new` puts the packages of your tools back and tells you which tools to install again

> **Note on Moving Directories:** Python virtual environments (`.venv`) store absolute paths internally. If you move `~/.local/containers` to a different disk or symlink it elsewhere, activate the virtualenv and update paths or reinstall the tool environment.

---

## Supported Tools

### Ollama

[Ollama](https://ollama.com/) is a local LLM runtime that supports models like Llama 3, Mistral, Phi, Gemma and many more.

| Detail | Value |
|---|---|
| Installer | Official `https://ollama.com/install.sh` |
| API port | `11434` |
| Models dir | `~/.local/containers/<name>/.ollama/models/` |
| Logs | `log/<container>/ollama.log` |

**Common commands inside the container:**
```bash
ollama pull llama3.2
ollama pull mistral
ollama run llama3.2
ollama list
```

**NVFP4 models** need Ollama's MLX engine, which the official installer leaves out on Linux (1.1 GB download, 1.9 GB on disk, x86-64 and NVIDIA only):
```bash
localai.sh install --with-mlx llm:ollama
localai.sh restart llm:ollama
localai.sh model pull llm:ollama qwen3.5:4b-nvfp4
```

- Pick a model that fits into GPU memory with 1-2 GB to spare. Ordinary (GGUF) models can be split between GPU and RAM; these should not be expected to.
- Models you already have keep using the normal engine.
- RTX 30 and 40 GPUs have no FP4 hardware: the format works there, but is not faster because of it. That needs an RTX 50.
- `localai.sh` reinstalls the engine after every Ollama update, because Ollama's installer deletes it. To remove it, uninstall and reinstall Ollama without `--with-mlx`; your models are kept.

---

### ComfyUI

[ComfyUI](https://github.com/comfyanonymous/ComfyUI) is a node-based stable diffusion UI supporting SDXL, Flux, ControlNet, LoRA, and more.

| Detail | Value |
|---|---|
| Source | GitHub `comfyanonymous/ComfyUI` |
| Web UI port | `8188` |
| PyTorch | Auto-detected: Latest CUDA (if NVIDIA GPU) or CPU-only |
| ComfyUI-Manager | Auto-installed by default (`custom_nodes/ComfyUI-Manager`) |
| Models dir | `~/.local/containers/<name>/comfyui/models/checkpoints/` |
| Logs | `log/<container>/comfyui.log` |

> 💡 **ComfyUI-Manager:** By default, [ComfyUI-Manager](https://github.com/ltdrdata/ComfyUI-Manager) is automatically installed and kept up to date during `localai.sh update`. To skip installing it, use `--no-install-comfyui-manager` (or `--no-manager`) during install, or set `COMFYUI_INSTALL_MANAGER=false` in `localai.conf`.

**Drop your `.safetensors` or `.ckpt` checkpoint files into:**
```
~/.local/containers/<name>/comfyui/models/checkpoints/
```

---

### Open WebUI

[Open WebUI](https://openwebui.com/) is an extensible, feature-rich, and user-friendly frontend for local LLMs (like Ollama).

| Detail | Value |
|---|---|
| Source | Official PyPI `open-webui` |
| Web UI port | `8080` |
| Environment | Dedicated Python virtual environment (`python3-venv`) |
| Data dir | `~/.local/containers/<name>/.openwebui/data/` |
| Logs | `log/<container>/openwebui.log` |

**To run Ollama and Open WebUI together:**
```bash
localai.sh start <container>:ollama,openwebui
```

---

### IOPaint

[IOPaint](https://github.com/Sanster/IOPaint) is a free and open-source image inpainting & outpainting tool powered by SOTA AI models (such as LaMa, MAT, etc.).

| Detail | Value |
|---|---|
| Source | Official PyPI `iopaint` |
| Web UI port | `8082` |
| Environment | Dedicated Python virtual environment (`python3-venv`) |
| PyTorch | Auto-detected: Latest CUDA (if NVIDIA GPU) or CPU-only |
| Models dir | `~/.local/containers/<name>/iopaint/models/` |
| Logs | `log/<container>/iopaint.log` |

**To install and start IOPaint:**
```bash
localai.sh install <container>:iopaint
localai.sh start <container>:iopaint
# Open http://localhost:8082 in your browser
```

---

### Whisper (Speaches / faster-whisper)

[Speaches](https://github.com/speaches-ai/speaches) is an OpenAI-compatible Speech-to-Text (STT) server powered by `faster-whisper` and PyTorch.

| Detail | Value |
|---|---|
| Source | GitHub `speaches-ai/speaches` (`faster-whisper`) |
| API port | `8083` |
| Environment | Dedicated Python virtual environment (`python3-venv`) |
| PyTorch | Auto-detected: Latest CUDA (if NVIDIA GPU) or CPU-only |
| App & Models dir | `~/.local/containers/<name>/whisper` (`~/.local/containers/<name>/whisper/models/`) |
| Logs | `log/<container>/whisper.log` |

**To install and run Whisper:**
```bash
# 1. Install Whisper in container:
localai.sh install speech:whisper

# 2. Download a model from Hugging Face:
localai.sh model pull speech:whisper Systran/faster-whisper-large-v3

# 3. List downloaded models:
localai.sh model list speech:whisper

# 4. Start the STT server:
localai.sh start speech:whisper

# 5. Transcribe an audio file directly:
localai.sh transcribe speech:whisper sample.wav --lang en --format json
```

---

### Native Viewer (WebKitGTK)

An ultra-lightweight, dedicated native app window engine based on Linux's official WebKitGTK stack (`gir1.2-webkit2-4.1` / `python3-gi`). Designed specifically to view local AI user interfaces without using the host desktop browser.

| Detail | Value |
|---|---|
| Engine | WebKitGTK (Ubuntu official system package) |
| Memory (RAM) | **~45 - 65 MB** |
| Address bar / Toolbars | **None** (Clean, distraction-free app window) |
| Shortcuts | `Ctrl+S` preserved for AI app workflows; `F5`/`Ctrl+R` for reload; `F11` for fullscreen |
| Runs in | Its own container (image `localai-viewer`, built once), started per window. Only it can reach your display, sound and clipboard |

**To install and run:**
```bash
# Explicit installation:
localai.sh install <container>:viewer

# Or simply open any tool (viewer installs automatically if missing):
localai.sh open image-gen:comfyui
localai.sh open my-ai-lab:openwebui
```

---

## Configuration & Memory Profiles

`localai.sh` uses a single unified `localai.conf` configuration file out of the box, pre-tuned especially for tight VRAM budgets like **RTX 4060 Mobile (8 GB VRAM)**:

1. **Quick Profile Mode**: Set `MEMORY_STRATEGY` under `[memory]` (or run `localai.sh config profile <aggressive|balanced|performance>`) to apply baseline VRAM/RAM optimizations (`aggressive_release`, `balanced_caching`, or `high_performance_pinned`).
2. **Fine-Tuning Mode**: The per-tool values in `localai.conf` are commented out so the strategy can set them. Any explicit `KEY=VALUE` parameter defined under a tool section (`[ollama]`, `[comfyui]`, `[openwebui]`, `[iopaint]`, `[whisper]`) overrides the baseline strategy defaults.

**Configuration Resolution Priority:**
1. `LOCALAI_CONFIG` environment variable (or `-c` / `--config <file>`)
2. `${XDG_CONFIG_HOME:-~/.config}/localai/localai.conf`
3. `<project-root>/localai.conf`
4. Built-in `aggressive_release` fallback (if no config file is found)

### Memory Strategies Explained

| Strategy | VRAM & RAM Management Behavior | Recommended For |
| :--- | :--- | :--- |
| `aggressive_release` | Immediate VRAM model offloading (`keep_alive=0`, `--disable-smart-memory`), single model slot (`OLLAMA_MAX_LOADED_MODELS=1`), 8-bit KV-cache (`OLLAMA_KV_CACHE_TYPE=q8_0`), VRAM desktop reservation (`OLLAMA_GPU_OVERHEAD=536870912`, `--reserve-vram 0.6`), Open WebUI embeddings on CPU (`DEVICE_TYPE=cpu`), PyTorch allocator anti-fragmentation guards, TCMalloc preloaded. | GPUs ≤ 8GB–12GB VRAM (e.g. RTX 4060 Mobile) or systems ≤ 32GB RAM |
| `balanced_caching` | 5-minute model warm retention in Ollama (`keep_alive=5m`), ComfyUI smart memory caching active, 8-bit KV-cache (`q8_0`), single model slot, VRAM reservation (`OLLAMA_GPU_OVERHEAD=536870912`, `--reserve-vram 0.6`), Open WebUI on CPU (`DEVICE_TYPE=cpu`). | Systems with 8GB–16GB VRAM & 32GB–64GB RAM |
| `high_performance_pinned` | Models permanently pinned in VRAM (`keep_alive=-1`), up to 4 parallel contexts, `--highvram` enabled in ComfyUI. | Dedicated AI workstations (16GB+ VRAM & 64GB+ RAM) |

### Key 8GB VRAM Optimization Parameters

- **`OLLAMA_MAX_LOADED_MODELS=1`**: Limits simultaneously loaded models in VRAM to 1, preventing multiple models from exhausting the 8GB VRAM pool.
- **`OLLAMA_KV_CACHE_TYPE=q8_0`**: Employs 8-bit KV-cache quantization, cutting context VRAM consumption by ~50% with negligible perplexity loss.
- **`OLLAMA_GPU_OVERHEAD=536870912`**: Explicitly reserves 512 MB VRAM for host desktop / display server (Xorg/Wayland) to avoid CUDA Out-Of-Memory crashes.
- **`COMFYUI_EXTRA_ARGS="... --reserve-vram 0.6 ..."`**: Directs ComfyUI to reserve 600 MB VRAM for the host OS and desktop environment.
- **`DEVICE_TYPE=cpu` & `USE_CUDA_DOCKER=false` (Open WebUI)**: Pins internal RAG/sentence-transformers embedding models to CPU, ensuring 100% of GPU VRAM is available for Ollama LLMs.
- **`IOPAINT_EXTRA_ARGS="--low-mem"` & `PYTORCH_CUDA_ALLOC_CONF`**: Enables low-memory processing and strict PyTorch memory segment fragmentation guards (`expandable_segments:True,garbage_collection_threshold:0.8,max_split_size_mb:128`).
- **WebKitGTK Native Viewer**: Configured with `DOCUMENT_VIEWER` cache model, on-demand hardware acceleration (`ON_DEMAND`), and disabled page cache to minimize window footprint (~45 MB RAM).

### Managing Configuration & Profiles

You can inspect or switch memory profiles directly via the CLI, or edit `localai.conf` manually:

```bash
# View active configuration file and memory strategy
localai.sh config show

# Switch to aggressive VRAM/RAM release (default, ideal for 8GB VRAM)
localai.sh config profile aggressive

# Switch to balanced caching (5m idle retention)
localai.sh config profile balanced

# Switch to high-performance pinned mode (16GB+ VRAM)
localai.sh config profile performance
```

---

## Adding New Tools

The tool system is completely modular and self-discovering. To add a new tool:

Simply create a new script file in `bin/tools/<mytool>.sh`. All `.sh` files placed in `bin/tools/` are sourced automatically by `localai.sh`, and tool names are dynamically discovered by `get_supported_tools()`. **There is no need to manually edit or maintain a `readonly SUPPORTED_TOOLS=(...)` array.**

Inside `bin/tools/<mytool>.sh`, describe the tool and implement the following standard functions. `TOOL_DATA` decides what `uninstall` keeps, `TOOL_VENV` enables rollback; the full list of fields is in `bin/common.sh`. Optional hooks: `tool_version_mytool` and `latest_revision_mytool` (used by `list` and `outdated`).

```bash
#!/usr/bin/env bash
set -euo pipefail

TOOL_TITLE[mytool]="My Tool"
TOOL_DESC[mytool]="What it does"
TOOL_PORT[mytool]=8085
TOOL_PORT_KEY[mytool]=MYTOOL_PORT
TOOL_PATHS[mytool]="mytool .mytool.user.env"
TOOL_DATA[mytool]="mytool/models"

# 1. Check if tool is installed
is_installed_mytool() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    [[ -d "${home_dir}/mytool" ]]
}

# 2. Install tool (idempotent)
install_mytool() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"

    log_header "Installing mytool → ${container}"
    ensure_base_packages "${container}" git curl procps

    # Installation logic inside container...
    log_success "mytool installed."
}

# 3. Start service
start_mytool() {
    local container="$1"
    local home_dir="${BASE_DIR}/${container}"
    local pid_f; pid_f="$(pid_file "${container}" "mytool")"
    # Must be inside the container's home; the log/ folder of the project is not visible there
    local log_f; log_f="$(service_log_file "${container}" mytool)"

    local port="8085"
    local start_script="
        set -e
        nohup mytool-server --port ${port} >> '${log_f}' 2>&1 &
        echo \"\$!\" > '${pid_f}'
    "

    # Uses the unified start_service_in_container helper with PID checks & port polling:
    start_service_in_container "${container}" "mytool" "${port}" "mytool-server" "${start_script}" 30 "http://localhost:${port}"
}

# 4. Stop service
stop_mytool() {
    stop_service_in_container "$1" "mytool" 15
}

# 5. Update tool (optional)
update_mytool() {
    local container="$1"
    log_header "Updating mytool → ${container}"
    # Update logic...
    log_success "mytool updated."
}

# 6. Uninstall tool
uninstall_mytool() {
    local container="$1"

    log_header "Uninstalling mytool ← ${container}"
    remove_app_files "${container}" mytool   # keeps TOOL_DATA; the service is already stopped
    log_success "mytool uninstalled from '${container}'."
}
```

Argument routing, validation, locking, install records, `open`, `--purge` and help work out of the box once the file is placed in `bin/tools/`. Run `make test` afterwards.

---

## Security Notes

- **Secrets and Authentication Tokens**: Sensitive secrets (such as `.webui_secret_key` or API keys) should never be stored in the root git repository. Open WebUI creates and manages its authentication secret keys directly inside each container's home directory (`~/.local/containers/<name>/.webui_secret_key`).
- **Network**: Services listen on `127.0.0.1` (this computer only). Most have no password, so set a host to `0.0.0.0` in `localai.conf` only if other devices on your network need access.
- **What containers can reach**: Tool containers are rootless and unprivileged. They see their own `~/.local/containers/<name>/` and the NVIDIA GPU, not the rest of your files or your desktop. They do share the host network, so a malicious ComfyUI custom node could still reach services on your computer and local network.
- **Locking & Concurrency**: Directory-based atomic locks prevent simultaneous overlapping install/update tasks across the same container instance.

---

## License

Copyright (c) 2026, wamuufan.

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
