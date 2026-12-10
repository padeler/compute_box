# compute_box — Plan

## Goal

- A disposable Docker image that offers a host's spare CPU/GPU to remote agents.
- Agents connect over SSH with public keys only.
- The stacks are preinstalled. The agent installs anything else as a normal user (no root).
- Nothing inside the box can reach the host's processes or filesystem.
- The box may open outbound connections to the host's LAN (the subnet of its default-route interface).
- Portable: runs on any Linux host with Docker and the NVIDIA Container Toolkit.
- Out of scope: Docker or containers inside the box.

## Threat model

- Agents are treated as untrusted.
- What must stay safe: host processes, host disks, other containers, private networks beyond the LAN.
- Accepted: agents can reach LAN services (outbound only). Keep sensitive LAN hosts out with extra CIDRs to `apply`.
- The box process tree never has root: the container runs entirely as the unprivileged user `agent`.
- Accepted risks: the shared kernel and the NVIDIA kernel driver. These are reduced with the hardening below and, optionally, gVisor.

## Runtime

- **Default:** `runc` + NVIDIA Container Toolkit, hardened:
  - `--user agent` (fixed UID, for example 1000). No setuid binaries in the image.
  - `--cap-drop ALL`, `--security-opt no-new-privileges`.
  - Docker's default seccomp and AppArmor profiles stay on.
  - `--read-only` root filesystem. Writable places: home volume, `/tmp` (tmpfs, exec allowed so builds work).
  - `--pids-limit`, `--memory`, `--cpus`.
  - GPUs are opt-in: the image sets `NVIDIA_VISIBLE_DEVICES=void`.
    - `compose.gpu.yaml` selects devices with `GPU_DEVICES` (index, list, UUID or `all`).
    - It uses `runtime: nvidia`, so the host must register that runtime (`nvidia-ctk runtime configure --runtime=docker`).
    - Reason: compose `device_ids` can't take a list from one env var.
  - Recommended on the host: `userns-remap` in `daemon.json`, so the container's UIDs map to unprivileged host UIDs.
- **Optional, stronger:** gVisor (`--runtime=runsc` with `--nvproxy`).
  - Same image, only the run flags change.
  - Supported now that Docker-in-Docker is dropped.
  - Requires a host driver version from gVisor's supported list.

## SSH

- `sshd` runs as `agent` (non-root sshd), so the only possible login is as `agent`.
  - Listens on a port above 1024 (for example 2222). No privilege separation is needed.
- Public key only: `PasswordAuthentication no`, `KbdInteractiveAuthentication no`.
- Keys folder mounted read-only at `/etc/compute_box/keys/`. Every `*.pub` file grants login.
  - Read through an `AuthorizedKeysCommand` script that is part of the image (read-only).
  - The agent can't add keys of its own.
- `AllowTcpForwarding yes` (tunnels), `GatewayPorts no`. No agent forwarding or X11.
- Host keys are generated on first start into the state volume, so the fingerprint stays the same until the box is reset.
- Start-up fails clearly if the keys folder is missing or empty.

## Preinstalled stacks

- Base: `nvidia/cuda:13.5.0-cudnn-devel-ubuntu26.04`. This is Ubuntu 26.04 LTS plus the CUDA toolkit (`nvcc`) and cuDNN.
  - Host driver 580 or newer is enough: CUDA 13.x minor-version compatibility.
- **C/C++:** build-essential (gcc/g++/make), clang, cmake, ninja, gdb, pkg-config.
- **Python:** the system `python3` + `uv` (the agent manages Python versions and environments in home).
- **Node:** the current Node LTS + `npm`. Global npm prefix set to `~/.npm-global`.
- **Rust:** stable toolchain in `/opt/rust` (read-only). `CARGO_HOME=~/.cargo` for the agent's crates and binaries.
- **Tools:** git, curl, wget, tmux, htop, nvtop, rsync, jq, unzip.
- **User-level installs (no root):** `uv`/`pip`, `npm -g` (prefix in home), `cargo install`.
  - If an agent needs a different Rust toolchain, it installs its own rustup in home.

## Storage and disposability

- Image filesystem: read-only.
- One named volume `<project>_home` → `/home/agent`. Holds user installs, work data, Ollama models and the SSH host keys.
- Reset the box: `docker compose down -v`, which removes the volume and gives a fresh box. No scheduled wipes.
- The only host path the box sees is the read-only keys folder.

## Network

- Publish only the SSH port.
- Egress: internet and the host's LAN (subnets on the default-route interface) allowed. Blocked:
  - extra CIDRs given to `apply`, even inside the LAN
  - private and reserved IPv4 ranges
  - the host's other directly connected subnets (Docker bridges, VPNs)
  - the host itself
  - all IPv6
- Enforced on the host by `host/egress-firewall.sh`: its own nftables table, matching bridges named `cbox*`.
  - It doesn't use `DOCKER-USER`, so it doesn't depend on Docker's firewall backend.
- The dedicated bridge `compute_box_net` has bridge name `cbox0` (`BRIDGE_NAME`).
- DNS: public resolvers (`DNS1`/`DNS2`). Docker forwards DNS from the box's namespace: a LAN resolver works, a resolver on the host or another private range is blocked.

## Deliverables

- `Dockerfile`
- `rootfs/usr/local/bin/compute-box-entrypoint` (checks keys, generates host keys, supervises sshd + `ollama serve`)
- `rootfs/etc/ssh/sshd_config`, `rootfs/usr/local/bin/compute-box-keys`
- `compose.yaml` (hardened runc profile), `compose.gpu.yaml` (GPU override), plus a gVisor variant (pending)
- `.env.example`: every setting with its default
- `host/egress-firewall.sh`, `host/compute-box-firewall.service`
- `README.md`: host setup, running, keys, reset, security notes
- `tests/smoke.sh`:
  - SSH login; password login rejected
  - `nvidia-smi` and a small CUDA kernel compiled with `nvcc`
  - DNS and internet reachable; Ollama API answers
  - user-level installs work
  - isolation checks: no root, no host mounts, host and private ranges blocked, LAN reachable, `sudo`/setuid not available

## Milestones

1. ✅ Image + non-root sshd + key handling, CPU only.
2. ✅ GPU via `compose.gpu.yaml`, CUDA base, stacks (C, Python, Node, Rust).
3. ✅ Hardened `compose.yaml` + firewall script (#1).
4. gVisor variant (#2, on hold).
5. ✅ Headless X service (#3).

## Decisions

- No Docker-in-Docker.
- No sudo; the box runs fully as non-root `agent`.
- SSH TCP tunnels allowed.
- One shared `agent` user.
- No scheduled wipes; reset by removing the volume.
- Ubuntu 26.04 LTS + CUDA 13.5, host driver ≥ 580.
- Stacks: C, Python (uv), Node (npm), Rust, git.
- Headless X (#3): opt-in (`HEADLESS_X=1`), GPU only, Xorg as `agent` on the first visible GPU with a fake monitor (`ConnectedMonitor` + `CustomEDID`). No VT, no input devices, no TCP. No WM or audio.
  - `XORG_CONNECTOR=none`: no display device (`UseDisplayDevice None`). The fake monitor needs DRM master, which the host compositor holds if it drives a display on that GPU; a non-root box can't (and mustn't) take it.
  - Driver capabilities `graphics,display` let the toolkit inject the host-matching Xorg driver; the image stays driver-agnostic.
- Ollama service: always the latest release (never pinned), localhost-only in the box, models in `~/.ollama`.
