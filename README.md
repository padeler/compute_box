# compute_box

Disposable, hardened SSH box that offers a host's spare CPU/GPU to remote agents.

- Agents log in as `agent` with a public key. No root, no sudo.
- Preinstalled: C/C++, CUDA 13.5, Python + uv, Node + npm, Rust, git.
- Services: Ollama (latest release at build time) on `127.0.0.1:11434` inside the box.
  - Models are stored in `~/.ollama` (home volume).
  - Agents reach it from the box or through a tunnel: `ssh -L 11434:127.0.0.1:11434 -p 2222 agent@<host>`.
  - Get a newer Ollama: rebuild (`docker compose build`). A new release invalidates the cached layer automatically.
- Optional headless X server (`HEADLESS_X=1`, GPU only): Xorg on the box's first GPU with a fake monitor, `DISPLAY=:0` inside the box.
- Agents install extra packages into their home directory with `uv`, `npm -g` or `cargo install`.

## Host requirements

- Linux with Docker + Compose.
- `nftables` (`nft`) and `iproute2` (`ip`) for the egress firewall.
- For GPUs:
  - NVIDIA driver ≥ 580.
  - NVIDIA Container Toolkit, with its runtime registered in Docker:
    ```sh
    sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker
    ```

## Egress firewall (host)

The box may reach the internet and the host's LAN, but not the host itself.

- `host/egress-firewall.sh` installs its own nftables table (`inet compute_box`). It applies to every Docker bridge named `cbox*`.
- It allows new connections from the box to the LAN: the subnets on the host's default-route interface(s).
- It drops new connections from the box to:
  - any extra CIDRs given to `apply`, even inside the LAN (keep sensitive LAN hosts out)
  - private, loopback, link-local, CGNAT, multicast and reserved IPv4 ranges
  - every other subnet the host is directly connected to (Docker bridges, VPNs)
  - the host itself, on any of its IPs and any port
  - anything over IPv6
- Outbound only: the LAN can't connect to the box, except to the published SSH port.
- Replies to inbound SSH and tunnels are unaffected.

Install it to run at boot (after the network is up, before Docker):

```sh
sudo install -m 755 host/egress-firewall.sh /usr/local/sbin/compute-box-egress-firewall
sudo install -m 644 host/compute-box-firewall.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now compute-box-firewall
```

Manual use: `sudo host/egress-firewall.sh apply [EXTRA_CIDR...] | remove | status`.

- The LAN and connected subnets are read when `apply` runs. Re-apply if the host's networks change.

## Run

Settings go in `.env` (read by Docker Compose from this folder) or in shell variables (these win):

```sh
cp .env.example .env   # then edit: KEYS_DIR is required, the rest are commented defaults
docker compose up -d --build
```

- GPU mode still needs `compose.gpu.yaml`: pass `-f`, or uncomment `COMPOSE_FILE` in `.env`.
- `tests/smoke.sh` ignores `.env`.

Without `.env`:

```sh
# Folder holding one or more *.pub files; each one grants login as "agent".
export KEYS_DIR=/path/to/pubkeys

# CPU only
docker compose up -d --build

# With GPUs (index, comma list, UUID, or "all")
GPU_DEVICES=0 docker compose -f compose.yaml -f compose.gpu.yaml up -d --build

# With GPU + headless X on that GPU
GPU_DEVICES=0 HEADLESS_X=1 docker compose -f compose.yaml -f compose.gpu.yaml up -d --build
```

Settings (`.env` or environment variables; all listed in `.env.example`):

| Variable | Default | Meaning |
|---|---|---|
| `KEYS_DIR` | required | Host folder with `*.pub` keys (mounted read-only) |
| `SSH_PORT` | `2222` | Host port for SSH |
| `CPUS` | `4` | CPU limit |
| `MEMORY` | `16g` | Memory limit |
| `PIDS_LIMIT` | `4096` | Process limit |
| `GPU_DEVICES` | required with `compose.gpu.yaml` | GPUs to expose |
| `HEADLESS_X` | `0` | `1`: run headless Xorg (`:0`) on the first GPU in `GPU_DEVICES`. Needs `compose.gpu.yaml` |
| `XORG_CONNECTOR` | `DP-0` | GPU output faked as connected (see `~/.compute_box/Xorg0.log` in the box for names). `none`: no fake monitor, fixed-size screen without RandR outputs; required if the host drives a display on that GPU (Xorg fails with "Failed to acquire modesetting permission") |
| `XORG_RESOLUTION` | `1920x1080` | X screen size; with a fake monitor, must be a mode of the built-in EDID (Dell S2725DS: up to 2560x1440) |
| `BRIDGE_NAME` | `cbox0` | Bridge interface name. Must start with `cbox` (the firewall matches on it); use a unique name per box |
| `DNS1`, `DNS2` | `1.1.1.1`, `9.9.9.9` | DNS resolvers for the box. LAN resolvers work; the host's own resolver is blocked |

## Connect

```sh
ssh -p 2222 agent@<host>
```

- The host key is created on first start. Its fingerprint appears in `docker compose logs`.
- Keys added to or removed from `KEYS_DIR` take effect on the next login, with no restart.
- SSH tunnels (`-L` / `-R`) are allowed.
- Agents find a usage guide at `~/README.md`: tools, limits, network, and the `~/work/<task-name>/` convention. Source: `rootfs/usr/share/compute_box/README.md`.

## Reset

```sh
docker compose down -v   # removes the home volume: user installs, data, host key
```

- `KEYS_DIR` must also be set for `down` (in `.env` or the shell).

## Security

- Runs as an unprivileged user with all capabilities dropped, `no-new-privileges`, no setuid binaries and a read-only root filesystem.
- The only host path the box sees is the read-only keys folder.
- Network: the box gets internet only once the host egress firewall is active (see above). Without it, the box can also reach the host and every network the host can.
- Headless X: Xorg runs as `agent` without a VT or input devices, TCP disabled. `compose.gpu.yaml` adds the `graphics,display` driver capabilities (GL/EGL/Vulkan libs and the host-matching Xorg driver).
- Not yet implemented: the gVisor profile (#2).

## Test

```sh
tests/smoke.sh                 # CPU
GPU_DEVICES=0 tests/smoke.sh   # with GPU
GPU_DEVICES=0 HEADLESS_X=1 tests/smoke.sh   # with GPU + headless X
sudo host/egress-firewall.sh apply && FIREWALL=1 tests/smoke.sh   # with firewall checks
```
