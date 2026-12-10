# compute_box

## Purpose

- A disposable, hardened Docker image that offers a host's spare CPU/GPU to remote agents over SSH (public key only).
- The box must never reach the host's processes or disks. Outbound connections to the host's LAN (default-route subnet) are allowed; other private ranges are blocked. Threat model and decisions: `PLAN.md`.

## Stack

- Base `nvidia/cuda:13.5.0-cudnn-devel-ubuntu26.04` (host driver ≥ 580).
- Preinstalled: C/C++ (gcc, clang, cmake), Python + uv, Node LTS + npm, Rust stable, git.
- Service: Ollama, always the latest release (not pinned), on `127.0.0.1:11434`.
- Optional service: headless Xorg on the first GPU (`HEADLESS_X=1`, GPU only), `DISPLAY=:0`.
- Plain Docker + `runc`. NVIDIA Container Toolkit for GPUs. No Docker-in-Docker.

## Layout

- `Dockerfile`: image. Node, uv and Rust versions are pinned ARGs; Ollama is always the latest. It writes the session env into `sshd_config` (`SetEnv`).
- `rootfs/`: files copied into the image.
  - `etc/ssh/sshd_config`: non-root sshd on port 2222.
  - `usr/local/bin/compute-box-entrypoint`: startup checks, host key, runs sshd + ollama + optional Xorg (exits if any dies).
  - `usr/local/bin/compute-box-xorg`: writes the Xorg config (BusID, fake monitor + EDID, or none with `XORG_CONNECTOR=none`) to `/tmp` and execs Xorg.
  - `usr/share/compute_box/edid/1080p.bin`: fake monitor EDID (Dell S2725DS).
  - `usr/local/bin/compute-box-keys`: `AuthorizedKeysCommand`, reads `/etc/compute_box/keys/*.pub`.
  - `usr/share/compute_box/README.md`: guide for agents, linked to `~/README.md` at startup. Keep it in sync with image changes.
- `compose.yaml`: hardened run profile (CPU). `compose.gpu.yaml`: GPU override (`GPU_DEVICES`).
- `.env.example`: template for `.env` (all settings, defaults). Keep in sync with compose variables.
- `host/egress-firewall.sh` + `host/compute-box-firewall.service`: host-side nftables egress firewall for `cbox*` bridges.
- `tests/smoke.sh`: end-to-end access, hardening, network, stacks and GPU tests. Ignores `.env` (`--env-file /dev/null`).

## Invariants (don't break)

- The container runs only as `agent`: no root, no sudo, no setuid, `cap_drop: ALL`, `no-new-privileges`, read-only rootfs.
- The only host path mounted is the read-only keys folder.
- GPUs are opt-in (`NVIDIA_VISIBLE_DEVICES=void` in the image).
- Box bridges are named `cbox*`; the firewall depends on it.

## Testing

- `tests/smoke.sh` (CPU), `GPU_DEVICES=0 tests/smoke.sh` (GPU), `GPU_DEVICES=0 HEADLESS_X=1 tests/smoke.sh` (GPU + X; add `XORG_CONNECTOR=none` if the host drives a display on that GPU), `FIREWALL=1 tests/smoke.sh` (with the firewall applied). All must pass before merging.

## More info

- `PLAN.md`: goals, threat model, milestones, decisions.
- `README.md`: host setup and usage.
- `git log`: history of each milestone.
