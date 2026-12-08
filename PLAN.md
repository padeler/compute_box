# compute_box — Plan

## Goal

- Docker image that offers a host's spare CPU/GPU to remote agents.
- Agents connect over SSH with public keys only.
- Agents can build and run Docker containers inside the box.
- Nothing inside the box can reach the host's processes, filesystem or LAN.
- Portable: runs on any Linux host where the required runtime is installed first.

## Threat model

- Agents are treated as fully untrusted, including root inside the box.
- What must stay safe: host processes, host disks, host LAN services.
- Accepted risks:
  - Shared kernel (with Sysbox) → kernel bugs are an escape path.
  - The GPU kernel driver is a large attack surface.
- If that's not acceptable → use the microVM variant (see Alternatives).

## Architecture decision

- **Runtime: Sysbox (`sysbox-runc`)** installed on the target host.
  - Unprivileged container with Linux user namespaces always on: root in the box is an unprivileged UID on the host.
  - Docker-in-Docker works natively, no `--privileged` and no host docker socket.
  - Inner `dockerd` runs as a normal service inside the box.
  - Deployment: install the Sysbox package, then `docker run --runtime=sysbox-runc ...`.
- **Never** use `--privileged`, a mounted `/var/run/docker.sock`, `--pid=host`, `--network=host` or bind mounts of host data dirs.

## GPU (highest risk — validate first)

- Sysbox doesn't officially support GPUs.
- Approach to try:
  - Pass the device nodes (`/dev/nvidia*`, `/dev/nvidia-uvm*`) with `--device`.
  - Install the NVIDIA userspace driver inside the box at start-up, matching the host driver version (read from `/proc/driver/nvidia/version`).
  - Install `nvidia-container-toolkit` inside the box so nested containers get `--gpus`.
- Choose the GPU on each host with an env var (`GPU_DEVICES=0` or a UUID).
- If this doesn't work → fall back to gVisor (`runsc --nvproxy`). gVisor isolates more strongly, but its I/O is slower and it only supports certain driver versions.

## Image contents

- Base: `ubuntu:24.04`.
- Packages: `openssh-server`, `docker-ce` (+ buildx and compose plugins), `nvidia-container-toolkit`, basic build tools, Python.
- One shared non-root user `agent` in the `docker` group. No password, no sudo.
  - Being in the `docker` group is effectively root inside the box. Accepted: it's still an unprivileged UID on the host, thanks to the Sysbox user namespace.
- Process supervision: systemd (Sysbox supports it) or a small entrypoint that starts `sshd` and `dockerd`. Prefer the entrypoint, since it's simpler.

## SSH hardening (`sshd_config`)

- `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`.
- Keys folder mounted read-only at `/etc/compute_box/keys/`. Every `*.pub` file in it grants login as `agent`.
  - `AuthorizedKeysFile none` + `AuthorizedKeysCommand`: a root-owned script that prints the contents of `keys/*.pub`.
  - Keys added or removed on the host take effect without a restart.
- `AllowUsers agent`. No agent forwarding or X11.
- `AllowTcpForwarding yes` (local and remote tunnels), `GatewayPorts no`.
  - Remote-forwarded ports bind only inside the box. The host firewall still blocks the LAN.
- Host keys stored in a persistent volume, so the fingerprint stays the same across restarts.
- Start-up fails clearly if the keys folder is missing or empty.

## Storage

- Named Docker volumes only:
  - `compute_box_home` → `/home/agent`
  - `compute_box_docker` → `/var/lib/docker` (inner images and containers)
  - `compute_box_hostkeys` → `/etc/ssh/hostkeys`
- Keys folder: bind-mounted read-only. This is the only host path the box can see.
- Optional disk quota: put the volumes on a dedicated filesystem or a loopback image of fixed size.

## Resource limits (set at `docker run`)

- `--cpus`, `--memory`, `--pids-limit`, chosen GPU(s).
- Exposed through env vars or a compose file.

## Network

- Publish only the SSH port (for example `2222:22`).
- Egress: internet allowed. Host and private subnets blocked (10/8, 172.16/12, 192.168/16, 169.254/16, the host's own IPs).
- Enforce on the **host** (`DOCKER-USER` iptables chain, via a provided script). Rules set inside the box can't be trusted, since box-root can change them.
- Dedicated Docker bridge network `compute_box_net`.

## Deliverables

- `Dockerfile`
- `entrypoint.sh` (checks keys, sets up the GPU driver, starts `dockerd` and `sshd`)
- `sshd_config`
- `compose.yaml` (runtime `sysbox-runc`, volumes, limits, network)
- `host/install-sysbox.sh`, `host/egress-firewall.sh`
- `README.md`: host setup, running, adding keys, security notes
- `tests/smoke.sh`: SSH login, `docker run hello-world` inside the box, `nvidia-smi` inside the box and inside a nested container, isolation checks (no host PIDs, no host mounts, LAN blocked)

## Milestones

1. Spike: Sysbox + GPU + nested `--gpus` on one host. Go or no-go for Sysbox.
2. Image, entrypoint, SSH hardening.
3. Compose file, volumes, limits.
4. Host firewall script.
5. Smoke and isolation tests, README.

## Alternatives (not chosen)

- **MicroVM (Kata or QEMU) with VFIO GPU passthrough**: a real VM boundary and the strongest option, but the host gives up the whole GPU and setup is heavier.
- **gVisor**: fallback if the GPU spike fails on Sysbox.
- **Rootless runc only**: simplest, but nested Docker is very limited.

## Decisions

- No sudo for `agent`; root only inside nested containers.
- SSH TCP tunnels allowed.
- One shared `agent` user; all keys in the mounted folder map to it.
- No scheduled wipes; state persists in volumes until removed manually.
