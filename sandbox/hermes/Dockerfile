# Hermes Agent (Nous Research) in a sandbox with the GPU, built like the Claude Code one next to
# it (../Dockerfile): your uid, no capabilities, an outbound allowlist set by root at start. See
# docs/hermes-sandbox.md.
#
#   sandbox/hermes/setup.sh       # writes sandbox/hermes/.env, builds this image, checks it
#
# Build context: sandbox/ (for init-firewall.sh and entrypoint.sh, shared with Claude's image).
ARG BASE=ubuntu:24.04
FROM ${BASE}

ARG UID=1000
ARG GID=1000
ARG EXTRA_PACKAGES=""
# Passed to Hermes's install.sh, e.g. "--channel main" for the tip of main.
ARG HERMES_INSTALL_ARGS=""

# git, curl, tar, xz: Hermes's installer. libatomic: the Node.js it installs. iptables: the
# firewall. util-linux (setpriv), procps, iproute: the entrypoint and the project's scripts.
# gcc: Triton compiles a launcher at run time. python3, jq, tmux: the project's scripts.
RUN set -eux; \
    if command -v dnf > /dev/null; then \
        dnf install -y --setopt=install_weak_deps=False git curl ca-certificates tar xz \
            libatomic iptables-nft iproute util-linux procps-ng findutils which less gcc gcc-c++ \
            make python3 jq tmux ${EXTRA_PACKAGES}; \
        dnf clean all; \
    else \
        export DEBIAN_FRONTEND=noninteractive; \
        apt-get update; \
        apt-get install -y --no-install-recommends git curl ca-certificates tar xz-utils \
            libatomic1 iptables iproute2 util-linux procps less gcc g++ make python3 jq tmux \
            ${EXTRA_PACKAGES}; \
        rm -rf /var/lib/apt/lists/*; \
    fi

RUN set -eux; \
    if id ubuntu > /dev/null 2>&1; then userdel -r ubuntu || true; fi; \
    getent group "${GID}" > /dev/null || groupadd -g "${GID}" agent; \
    useradd -m -u "${UID}" -g "${GID}" -d /home/agent -s /bin/bash agent

# Hermes installs everything under ~/.hermes (its code, its own Python, Node and uv, ~2.8 GB)
# and puts a launcher in ~/.local/bin. Installed here as the agent, then the first start copies
# /home/agent into the hermes-home volume (compose.yml), where Hermes keeps its config, memory
# and sessions. Later updates go into that volume: `sandbox/hermes/hermes.sh update`.
# No browser and no computer use: nothing to drive in here. No gateway service: no systemd.
USER agent
RUN set -eux; \
    curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh \
        -o /tmp/hermes-install.sh; \
    HOME=/home/agent bash /tmp/hermes-install.sh --non-interactive --skip-browser \
        --skip-computer-use --no-gateway-service ${HERMES_INSTALL_ARGS}; \
    rm -f /tmp/hermes-install.sh /home/agent/.hermes/.hermes-update-in-progress.lock; \
    /home/agent/.local/bin/hermes --version
USER root

COPY init-firewall.sh entrypoint.sh /usr/local/sbin/
RUN chmod 0755 /usr/local/sbin/init-firewall.sh /usr/local/sbin/entrypoint.sh

ENV HOME=/home/agent \
    PATH=/home/agent/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility \
    VLLM_NO_USAGE_STATS=1 DO_NOT_TRACK=1 \
    HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1

ENTRYPOINT ["/usr/local/sbin/entrypoint.sh"]
CMD ["sleep", "infinity"]
