#!/bin/bash
# Set up Claude Code in a Docker sandbox with the GPU (README.md): checks the host, writes .env
# and compose.mounts.yml next to this script, builds the image, starts the container and checks
# the GPU and the firewall from inside. Everything it prints also goes to setup.txt here.
#
# The sandbox folder works on its own (export.sh copies it anywhere): WORKSPACE names the folder
# the agent works in. Inside a git checkout (sandbox/ in a repository), that checkout is the
# default. Later runs keep the last settings from .env.
#
#   sandbox/setup.sh                                  # in a repository that holds sandbox/
#   WORKSPACE=~/projects/myrepo ~/agent-sandbox/setup.sh
#   REBUILD=1 sandbox/setup.sh                        # fresh image (new Claude Code version)
#
# Settings (environment):
#   WORKSPACE       the folder Claude works in, read-write, at its host path
#   ALLOW_DOMAINS   more HTTPS hosts, e.g. "pypi.org files.pythonhosted.org"
#   EXTRA_RO        more host folders to mount read-only at the same path
#   HF_CACHE        a Hugging Face cache outside the workspace, read-only
#   MEM_LIMIT       memory cap (default 26g), EXTRA_PACKAGES (e.g. gcc15-c++), BASE (base image)
#   SECRETS_FILE    the login (default ~/.config/hyperinkling-sandbox/secrets.env)
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tag=setup
# shellcheck source=lib.sh
. "$here/lib.sh"
cd "$here"
log=$here/setup.txt
exec > >(tee "$log") 2>&1
say "$(date -Is) on $(hostname), $(. /etc/os-release && echo "$PRETTY_NAME")"

sb_load_env "$here/.env" WORKSPACE ALLOW_DOMAINS EXTRA_RO HF_CACHE MEM_LIMIT EXTRA_PACKAGES BASE SECRETS_FILE
sb_check_host

WORKSPACE=$(sb_workspace "$here") || exit 1
sb_ro_mounts "$WORKSPACE"
[ -n "$NSYS_BIN" ] || say "no nsys on the host: profiling (nsys) will not run in the sandbox"
sb_write_mounts "$here/compose.mounts.yml" claude
base=$(sb_base_image) || exit 1

# --- the login, outside the workspace (the agent can read every file in it) -------------------
secrets=${SECRETS_FILE:-$HOME/.config/hyperinkling-sandbox/secrets.env}
if [ ! -f "$secrets" ]; then
	mkdir -p "$(dirname "$secrets")"
	(umask 077 && : > "$secrets")
	say "made $secrets (empty): put CLAUDE_CODE_OAUTH_TOKEN=... (from 'claude setup-token')" \
		"or ANTHROPIC_API_KEY=... in it, or log in inside the container (README.md)"
fi
chmod 600 "$secrets"

cat > "$here/.env" <<-EOF
	# Written by setup.sh on $(date -I); run it again rather than editing by hand.
	WORKSPACE=$WORKSPACE
	NSYS_BIN=${NSYS_BIN:-/usr/local/bin}
	BASE=$base
	UID=$(id -u)
	GID=$(id -g)
	EXTRA_PACKAGES=${EXTRA_PACKAGES:-}
	ALLOW_DOMAINS=${ALLOW_DOMAINS:-}
	EXTRA_RO=${EXTRA_RO:-}
	HF_CACHE=${HF_CACHE:-}
	MEM_LIMIT=${MEM_LIMIT:-26g}
	SECRETS_FILE=$secrets
EOF
say "workspace $WORKSPACE (read-write), base image $base"
say "read-only mounts: ${RO[*]:-none}"

# --- build, start, check ------------------------------------------------------------------
compose=(docker compose -f "$here/compose.yml" -f "$here/compose.mounts.yml")
build_args=()
[ -n "${REBUILD:-}" ] && build_args=(--no-cache --pull)
"${compose[@]}" build ${build_args[@]+"${build_args[@]}"}
"${compose[@]}" up -d --force-recreate
sb_wait_firewall claude
inside() { "${compose[@]}" exec -T -u agent claude "$@"; }
say "checks from inside the container:"
inside nvidia-smi --query-gpu=name,memory.total,compute_cap --format=csv,noheader \
	|| die "no GPU in the container"
if [ -x "$WORKSPACE/venv/bin/python" ]; then
	inside "$WORKSPACE/venv/bin/python" -c 'import torch; print("torch", torch.__version__, "cuda", torch.cuda.is_available(), torch.cuda.get_device_capability())' \
		|| say "WARNING: the workspace's venv does not run in the container (error above)"
fi
inside id -u | grep -qx "$(id -u)" || die "the agent does not have your uid"
if inside curl -s --max-time 5 -o /dev/null https://huggingface.co; then
	die "huggingface.co is reachable from the container: the firewall is not working"
fi
say "firewall: huggingface.co refused, as it should be"
inside claude --version || die "claude does not start in the container"
say "ready. Next: log in once ($here/agent.sh claude)"
if [ -f "$WORKSPACE/scripts/claude_loop.py" ]; then
	say "then a loop: $here/agent.sh python3 scripts/claude_loop.py --help"
fi
