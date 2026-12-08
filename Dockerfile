# compute_box: disposable SSH-accessible compute box (CPU/GPU) for remote agents.
# Runs entirely as the unprivileged user "agent"; see PLAN.md for the threat model.
FROM nvidia/cuda:13.5.0-cudnn-devel-ubuntu26.04

ARG AGENT_UID=1000
ARG AGENT_GID=1000

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server \
    && rm -rf /var/lib/apt/lists/*

# Replace the stock "ubuntu" user (UID 1000) with "agent". No password, no sudo.
RUN if id ubuntu >/dev/null 2>&1; then userdel -r ubuntu; fi \
    && groupadd -g "${AGENT_GID}" agent \
    && useradd -m -u "${AGENT_UID}" -g agent -s /bin/bash agent \
    && passwd -l agent

COPY --chmod=644 rootfs/etc/ssh/sshd_config /etc/ssh/sshd_config
COPY --chmod=755 rootfs/usr/local/bin/ /usr/local/bin/

# Drop image-provided host keys (generated per box at first start) and all setuid/setgid bits.
RUN rm -f /etc/ssh/ssh_host_* \
    && find / -xdev -perm /6000 -type f -exec chmod ug-s {} + \
    && mkdir -p /etc/compute_box/keys

USER agent
WORKDIR /home/agent
EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/compute-box-entrypoint"]
