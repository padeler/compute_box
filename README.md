# compute_box

Disposable, hardened SSH box that offers a host's spare CPU/GPU to remote agents.

- Agents log in as `agent` with a public key. No root, no sudo.
- Preinstalled: C/C++, CUDA 13.5, Python + uv, Node + npm, Rust, git.
- Agents install extra packages into their home directory with `uv`, `npm -g` or `cargo install`.

## Host requirements

- Linux with Docker + Compose.
- For GPUs:
  - NVIDIA driver ≥ 580.
  - NVIDIA Container Toolkit, with its runtime registered in Docker:
    ```sh
    sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker
    ```

## Run

```sh
# Folder holding one or more *.pub files; each one grants login as "agent".
export KEYS_DIR=/path/to/pubkeys

# CPU only
docker compose up -d --build

# With GPUs (index, comma list, UUID, or "all")
GPU_DEVICES=0 docker compose -f compose.yaml -f compose.gpu.yaml up -d --build
```

Settings (environment variables):

| Variable | Default | Meaning |
|---|---|---|
| `KEYS_DIR` | required | Host folder with `*.pub` keys (mounted read-only) |
| `SSH_PORT` | `2222` | Host port for SSH |
| `CPUS` | `4` | CPU limit |
| `MEMORY` | `16g` | Memory limit |
| `PIDS_LIMIT` | `4096` | Process limit |
| `GPU_DEVICES` | required with `compose.gpu.yaml` | GPUs to expose |

## Connect

```sh
ssh -p 2222 agent@<host>
```

- The host key is created on first start. Its fingerprint appears in `docker compose logs`.
- Keys added to or removed from `KEYS_DIR` take effect on the next login, with no restart.
- SSH tunnels (`-L` / `-R`) are allowed.

## Reset

```sh
docker compose down -v   # removes the home volume: user installs, data, host key
```

## Security

- Runs as an unprivileged user with all capabilities dropped, `no-new-privileges`, no setuid binaries and a read-only root filesystem.
- The only host path the box sees is the read-only keys folder.
- Not yet implemented: blocking LAN egress on the host, and the gVisor profile. See `PLAN.md`.

## Test

```sh
tests/smoke.sh                 # CPU
GPU_DEVICES=0 tests/smoke.sh   # with GPU
```
