# compute_box: disposable SSH-accessible compute box (CPU/GPU) for remote agents.
# Runs entirely as the unprivileged user "agent"; see PLAN.md for the threat model.
ARG UV_VERSION=0.13.13
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM nvidia/cuda:13.5.0-cudnn-devel-ubuntu26.04

ARG AGENT_UID=1000
ARG AGENT_GID=1000

ENV DEBIAN_FRONTEND=noninteractive
# GPUs are opt-in: the CUDA base sets "all", which would expose every GPU wherever
# nvidia is the default runtime. compose.gpu.yaml / --gpus select devices explicitly.
ENV NVIDIA_VISIBLE_DEVICES=void

ARG NODE_VERSION=26.14.0
ARG RUST_VERSION=1.100.1

# --- System packages: SSH, C/C++ toolchain, Python, common tools ---
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        openssh-server openssh-client ca-certificates curl wget git git-lfs \
        build-essential clang lld cmake ninja-build gdb pkg-config \
        python3 python3-dev python3-venv \
        tmux htop nvtop rsync jq unzip zip xz-utils zstd less file procps \
        xserver-xorg-core xkb-data x11-xkb-utils x11-xserver-utils x11-utils mesa-utils \
    && rm -rf /var/lib/apt/lists/*

# --- uv (Python versions, venvs, packages; all user-level) ---
COPY --from=uv /uv /uvx /usr/local/bin/

# --- Node.js LTS + npm (official tarball, checksum-verified) ---
RUN set -eu; \
    tarball="node-v${NODE_VERSION}-linux-x64.tar.xz"; \
    cd /tmp; \
    curl -fsSLO "https://nodejs.org/dist/v${NODE_VERSION}/${tarball}"; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" | grep " ${tarball}\$" | sha256sum -c -; \
    mkdir -p /opt/node; \
    tar -xJf "${tarball}" -C /opt/node --strip-components=1 --no-same-owner; \
    rm "${tarball}"

# --- Rust stable toolchain (read-only in /opt/rust; agent crates go to ~/.cargo) ---
ENV RUSTUP_HOME=/opt/rust/rustup
RUN set -eu; \
    url="https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init"; \
    cd /tmp; \
    curl -fsSLO "${url}"; \
    echo "$(curl -fsSL "${url}.sha256" | cut -d' ' -f1)  rustup-init" | sha256sum -c -; \
    chmod +x rustup-init; \
    CARGO_HOME=/opt/rust/cargo ./rustup-init -y --no-modify-path --profile minimal \
        --default-toolchain "${RUST_VERSION}" --component rustfmt,clippy; \
    rm rustup-init; \
    rm -rf /opt/rust/cargo/registry

# --- Ollama: always the latest release (deliberately not pinned) ---
# BuildKit re-checks remote ADD sources on every build: a new release changes this
# checksum file, which invalidates the cache and reinstalls Ollama below.
ADD https://github.com/ollama/ollama/releases/latest/download/sha256sum.txt /tmp/ollama.sha256
RUN set -eu; \
    cd /tmp; \
    curl -fsSLO "https://github.com/ollama/ollama/releases/latest/download/ollama-linux-amd64.tar.zst"; \
    grep ' ./ollama-linux-amd64.tar.zst$' ollama.sha256 | sha256sum -c -; \
    zstd -dc ollama-linux-amd64.tar.zst | tar -x -C /usr/local --no-same-owner; \
    rm ollama-linux-amd64.tar.zst ollama.sha256; \
    /usr/local/bin/ollama --version 2>&1 | tail -1

# Session environment. sshd does not pass the image ENV to SSH sessions, so these
# values are also written into sshd_config (SetEnv) below.
ENV CARGO_HOME=/home/agent/.cargo \
    NPM_CONFIG_PREFIX=/home/agent/.npm-global \
    LANG=C.UTF-8 \
    OLLAMA_HOST=127.0.0.1:11434 \
    PATH=/home/agent/.local/bin:/home/agent/.cargo/bin:/home/agent/.npm-global/bin:/opt/rust/cargo/bin:/opt/node/bin:/usr/local/nvidia/bin:/usr/local/cuda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Replace the stock "ubuntu" user (UID 1000) with "agent". No password, no sudo.
RUN if id ubuntu >/dev/null 2>&1; then userdel -r ubuntu; fi \
    && groupadd -g "${AGENT_GID}" agent \
    && useradd -m -u "${AGENT_UID}" -g agent -s /bin/bash agent \
    && passwd -l agent

COPY --chmod=644 rootfs/etc/ssh/sshd_config /etc/ssh/sshd_config
RUN printf 'SetEnv' >> /etc/ssh/sshd_config \
    && for v in PATH LD_LIBRARY_PATH LIBRARY_PATH CUDA_VERSION RUSTUP_HOME CARGO_HOME NPM_CONFIG_PREFIX LANG OLLAMA_HOST; do \
        eval "val=\${$v:?$v is not set}"; printf ' %s="%s"' "$v" "$val" >> /etc/ssh/sshd_config; \
    done \
    && echo >> /etc/ssh/sshd_config
COPY --chmod=755 rootfs/usr/local/bin/ /usr/local/bin/
COPY --chmod=644 rootfs/usr/share/compute_box/README.md /usr/share/compute_box/README.md
COPY --chmod=644 rootfs/usr/share/compute_box/edid/ /usr/share/compute_box/edid/

# Drop image-provided host keys (generated per box at first start) and all setuid/setgid bits.
RUN rm -f /etc/ssh/ssh_host_* \
    && find / -xdev -perm /6000 -type f -exec chmod ug-s {} + \
    && mkdir -p /etc/compute_box/keys \
    && chmod 755 /usr/share/compute_box /usr/share/compute_box/edid

USER agent
WORKDIR /home/agent
EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/compute-box-entrypoint"]
