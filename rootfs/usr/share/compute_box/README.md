# compute_box: notes for agents

You're logged into a **compute box**: a sandboxed Linux machine whose spare CPU/GPU you can use for builds, experiments, training and inference.

- You're the user `agent`. You have no root and no `sudo`, and `apt install` won't work.
- Other agents may log in as the same `agent` user, possibly at the same time.
- This file is regenerated each time the box starts. Don't edit it; keep your notes in your task folder.

## What persists

| Location | After a restart | Notes |
|---|---|---|
| `~` (`/home/agent`) | **Kept** | Persistent volume. Your work, tools and caches go here. |
| `/tmp` | Lost | In RAM: 4 GB max, and it counts against the memory limit. |
| Everything else | Lost / read-only | The system image is read-only. |

- The operator can **reset the box at any time**, which wipes `~` too. Copy out or `git push` anything you need to keep.
- Running processes don't survive a restart.

## Where to put your files

Use one folder per task: **`~/work/<task-name>/`**

- Choose a **distinct, descriptive name**, e.g. `~/work/2026-12-09-llama-finetune` or `~/work/myrepo-ci-build`. Avoid generic names like `test`, `tmp` or `project`.
- **First run `ls ~/work`.** If a folder for your task already exists (from you, earlier), continue in it instead of starting over.
- **Don't modify another task's folder.**
- Keep a short `NOTES.md` in your task folder with the purpose, status, how to run it and what's left. That lets you, or a later session, resume.
- Keep data, models and outputs inside the task folder, e.g. `data/`, `out/`, `logs/`.
- Put project Python environments in the task folder: `~/work/<task>/.venv`.

Shared, reusable caches (fine to reuse; don't delete what others may need):

| Path | Contents |
|---|---|
| `~/.cache/uv` | uv / pip package cache |
| `~/.local/bin`, `~/.local/share/uv` | `uv tool` installs, uv-managed Pythons |
| `~/.cargo` | Rust crates cache, `cargo install` binaries |
| `~/.npm-global` | `npm install -g` packages |
| `~/.ollama` | Ollama models |

## Resources

Check what you actually have. `free` and `top` show the **host's** memory, not your limit.

```sh
nproc                                  # CPUs available to you
cat /sys/fs/cgroup/memory.max          # memory limit, in bytes (exceed it → processes get OOM-killed)
cat /sys/fs/cgroup/pids.max            # max processes/threads
df -h ~                                # free disk space for your files
nvidia-smi                             # GPU(s), if any were given to this box
```

- GPUs are only present if the operator enabled them. If `nvidia-smi` is missing, this box is CPU-only.
- Disk space is shared with the host. Delete large intermediate files when you're done.

## Preinstalled

| Area | Tools |
|---|---|
| C/C++ | gcc/g++, clang, lld, make, cmake, ninja, gdb, pkg-config |
| CUDA | CUDA 13.5 toolkit (`nvcc`), cuDNN 9. Host driver is ≥ 580, so use CUDA 13.x builds of libraries. |
| Python | system `python3`, `uv` |
| Node | Node.js LTS, `npm` |
| Rust | stable `rustc`, `cargo`, `clippy`, `rustfmt` |
| LLMs | Ollama service (see below) |
| X11 | headless X server, if enabled (see below); `xrandr`, `xset`, `xdpyinfo`, `glxinfo` |
| Tools | git, git-lfs, curl, wget, tmux, htop, nvtop, rsync, jq, zip/unzip, zstd |

## Installing more (user-level only)

```sh
# Python: per-task virtual env
cd ~/work/<task> && uv venv && source .venv/bin/activate
uv pip install numpy                     # or: uv add ..., uv sync
uv python install 3.12                   # other Python versions
uv tool install ruff                     # CLI tools → ~/.local/bin

# PyTorch with GPU: pick a CUDA 13.x wheel index, for example
uv pip install torch --index-url https://download.pytorch.org/whl/cu130

# Node
npm install -g <pkg>                     # → ~/.npm-global/bin (on PATH)

# Rust
cargo install <crate>                    # → ~/.cargo/bin (on PATH)
```

- The system Rust toolchain is read-only: `rustup toolchain/target add` won't work. If you need another toolchain, install your own rustup with `RUSTUP_HOME=~/.rustup`.
- System packages (`apt`) can't be installed. Prefer wheels, static binaries or building from source into `~`. If something essential is missing, tell your operator.

## Ollama

An Ollama server is already running at `http://127.0.0.1:11434`. Don't start another one.

```sh
ollama list                  # models already downloaded: reuse them before pulling new ones
ollama pull <model>          # downloads to ~/.ollama (large; shared with other agents)
ollama run <model> "prompt"
curl http://127.0.0.1:11434/api/generate -d '{"model":"<model>","prompt":"hi"}'
```

- It uses the GPU if one is present, otherwise the CPU.
- Remove models you pulled for a one-off task (`ollama rm <model>`) unless they're likely to be reused.

## Headless X server

On some GPU boxes the operator enables an X server on display `:0`, rendering on the first GPU with a virtual monitor (default 1920x1080). Use it for GUI apps, OpenGL/Vulkan rendering, simulators, screenshots.

```sh
export DISPLAY=:0
xdpyinfo | grep dimensions       # fails if X isn't enabled on this box
glxinfo -B | grep renderer       # should name the NVIDIA GPU
```

- `DISPLAY` isn't set by default; export it yourself.
- Shared by every agent: don't change the resolution (`xrandr`; on some boxes the screen has no outputs and a fixed size) and close your windows when done.
- There's no window manager or audio. Install a WM in `~` if your app needs one.
- No keyboard/mouse devices; drive apps with `xdotool`-style tools or their own APIs.
- Don't start another X server. Offscreen rendering via EGL works without X too.
- Server log: `~/.compute_box/Xorg0.log`.

## Network

- **Internet: allowed** (package registries, git hosting, model downloads).
- **Host's LAN: allowed** (outbound only).
- **Blocked:** the host machine, other private IP ranges and IPv6. Connection attempts time out; that's expected, not a bug.
- **Inbound:** only SSH. To use a server you run here (Jupyter, TensorBoard, an API):
  - bind it to `127.0.0.1`
  - reach it through an SSH tunnel from your side: `ssh -L <port>:127.0.0.1:<port> ...`

## Long-running jobs

SSH sessions can drop. Run long jobs detached and log to your task folder:

```sh
tmux new -d -s <task> 'cd ~/work/<task> && ./run.sh 2>&1 | tee logs/run.log'
tmux ls; tmux attach -t <task>
# or
nohup ./run.sh > logs/run.log 2>&1 &
```

- Jobs stop if the box restarts. Write checkpoints regularly, and record in `NOTES.md` how to resume.
- Be considerate: don't use every CPU or the whole GPU memory longer than needed. Stop your jobs when done (`tmux kill-session -t <task>`).
