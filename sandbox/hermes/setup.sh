#!/bin/bash
# Set up Hermes Agent in a Docker sandbox with the GPU (README.md): checks the host, writes .env
# and compose.mounts.yml next to this script, builds the image, starts the container, checks the
# GPU, the firewall and the model server from inside, and points Hermes at the model.
# Everything it prints also goes to one file to share: setup.txt, next to this script.
#
# The sandbox folder works on its own (../export.sh copies it anywhere): WORKSPACE names the
# folder Hermes works in. Inside a git checkout (sandbox/ in a repository), that checkout is
# the default.
#
#   BASE_URL=http://100.101.102.103:8080/v1 sandbox/hermes/setup.sh     # first time
#   sandbox/hermes/setup.sh                                             # again: keeps .env
#
# Settings (environment; later runs keep the last values from sandbox/hermes/.env):
#   BASE_URL        the local model server's OpenAI-compatible URL, ending in /v1. Use the
#                   address the server listens on (Tailscale or LAN IP), or
#                   http://host.docker.internal:<port>/v1 for one bound to 0.0.0.0.
#   MODEL           the model id to ask for (default: the first one the server lists)
#   CONTEXT_LENGTH  tell Hermes the context window if it cannot detect it (it needs 64k+)
#   WORKSPACE       the folder Hermes works in, read-write (default: the git checkout that
#                   holds the sandbox folder, if any)
#   CLOUD_DOMAINS   HTTPS hosts of the cloud provider for runs that need the GPU free
#                   (default: openrouter.ai; empty: local model only)
#   ALLOW_DOMAINS   more HTTPS hosts, e.g. "pypi.org files.pythonhosted.org"
#   EXTRA_RO        more host folders to mount read-only at the same path
#   HF_CACHE        a Hugging Face cache outside the workspace, read-only
#   MEM_LIMIT       memory cap (default 26g), EXTRA_PACKAGES, BASE (base image)
#   REBUILD=1       build the image from scratch (Hermes itself updates with hermes.sh update)
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
sandbox=$(cd "$here/.." && pwd)
tag=hermes-setup
# shellcheck source=../lib.sh
. "$sandbox/lib.sh"
cd "$here"
log=$here/setup.txt
exec > >(tee "$log") 2>&1
say "$(date -Is) on $(hostname), $(. /etc/os-release && echo "$PRETTY_NAME")"

sb_load_env "$here/.env" BASE_URL MODEL CONTEXT_LENGTH WORKSPACE CLOUD_DOMAINS ALLOW_DOMAINS \
	EXTRA_RO HF_CACHE MEM_LIMIT EXTRA_PACKAGES BASE SECRETS_FILE
sb_check_host

# --- the model server ----------------------------------------------------------------------
[ -n "${BASE_URL:-}" ] || die "set BASE_URL to the model server, e.g." \
	"BASE_URL=http://\$(tailscale ip -4):8080/v1 sandbox/hermes/setup.sh"
endpoint=$(python3 - "$BASE_URL" <<-'PY'
	import sys, urllib.parse
	u = urllib.parse.urlsplit(sys.argv[1])
	if u.scheme not in ("http", "https") or not u.hostname:
	    sys.exit(f"not an http(s) URL: {sys.argv[1]}")
	print(f"{u.hostname}:{u.port or (443 if u.scheme == 'https' else 80)}")
	PY
) || die "BASE_URL: $endpoint"
case "${endpoint%:*}" in
	localhost | 127.* | ::1 | 0.0.0.0)
		die "BASE_URL points at $endpoint, which inside the container is the container itself." \
			"Use the address the server listens on (its Tailscale or LAN IP), or bind the server" \
			"to 0.0.0.0 and use http://host.docker.internal:${endpoint##*:}/v1" ;;
esac

# --- the workspace, and what it needs read-only at the same paths ------------------------------
WORKSPACE=$(sb_workspace "$sandbox") || exit 1
sb_ro_mounts "$WORKSPACE"
sb_write_mounts "$here/compose.mounts.yml" hermes
base=$(sb_base_image) || exit 1

# --- secrets, outside the workspace (Hermes can read every file in it) -------------------------
secrets=${SECRETS_FILE:-$HOME/.config/hyperinkling-sandbox/hermes.env}
if [ ! -f "$secrets" ]; then
	mkdir -p "$(dirname "$secrets")"
	(umask 077 && cat > "$secrets") <<-'EOF'
		# Keys for the Hermes sandbox (hermes/setup.sh). Restart after a change:
		# hermes/hermes.sh down; hermes/hermes.sh up
		# The local model server's key (its API_KEY), empty if it takes none.
		LOCAL_API_KEY=
		# A cloud provider for runs that need the GPU free (CLOUD_DOMAINS opens its host):
		# OPENROUTER_API_KEY=
	EOF
	say "made $secrets: put the model server's key in LOCAL_API_KEY= (and OPENROUTER_API_KEY= for the cloud)"
fi
chmod 600 "$secrets"

cloud=${CLOUD_DOMAINS-openrouter.ai}
cat > "$here/.env" <<-EOF
	# Written by sandbox/hermes/setup.sh on $(date -I); run it again rather than editing by hand.
	WORKSPACE=$WORKSPACE
	NSYS_BIN=${NSYS_BIN:-/usr/local/bin}
	LOCAL_BASE_URL=$BASE_URL
	LOCAL_MODEL=${MODEL:-}
	CONTEXT_LENGTH=${CONTEXT_LENGTH:-}
	ALLOW_ENDPOINTS=$endpoint
	CLOUD_DOMAINS=$cloud
	FIREWALL_DOMAINS=$cloud
	ALLOW_DOMAINS=${ALLOW_DOMAINS:-}
	EXTRA_RO=${EXTRA_RO:-}
	HF_CACHE=${HF_CACHE:-}
	BASE=$base
	UID=$(id -u)
	GID=$(id -g)
	EXTRA_PACKAGES=${EXTRA_PACKAGES:-}
	MEM_LIMIT=${MEM_LIMIT:-26g}
	SECRETS_FILE=$secrets
EOF
say "wrote .env: workspace $WORKSPACE, model server $endpoint, cloud ${cloud:-none}, base $base"
say "read-only mounts: ${RO[*]:-none}"

# --- build, start, check --------------------------------------------------------------------
compose=(docker compose -f "$here/compose.yml" -f "$here/compose.mounts.yml")
build_args=()
[ -n "${REBUILD:-}" ] && build_args=(--no-cache --pull)
"${compose[@]}" build ${build_args[@]+"${build_args[@]}"}
"${compose[@]}" up -d --force-recreate
sb_wait_firewall hermes
"${compose[@]}" logs hermes
inside() { "${compose[@]}" exec -T -u agent hermes "$@"; }
say "checks from inside the container:"
inside nvidia-smi --query-gpu=name,memory.total,compute_cap --format=csv,noheader \
	|| die "no GPU in the container"
if [ -x "$WORKSPACE/venv/bin/python" ]; then
	inside "$WORKSPACE/venv/bin/python" -c 'import torch; print("torch", torch.__version__, "cuda", torch.cuda.is_available(), torch.cuda.get_device_capability())' \
		|| say "WARNING: the workspace's venv does not run in the container (error above); Hermes itself does not need it"
fi
inside id -u | grep -qx "$(id -u)" || die "the agent does not have your uid"
if inside curl -s --max-time 5 -o /dev/null https://example.com; then
	die "example.com is reachable from the container: the firewall is not working"
fi
say "firewall: example.com refused, as it should be"
inside hermes --version || die "hermes does not start in the container"

# The model: what the server lists, through the firewall, with the key from the secrets file.
models=$(inside sh -c 'curl -sf --max-time 10 ${LOCAL_API_KEY:+-H "Authorization: Bearer $LOCAL_API_KEY"} "$LOCAL_BASE_URL/models"' || true)
if [ -n "$models" ]; then
	ids=$(printf '%s' "$models" | python3 -c 'import json, sys; print(" ".join(m["id"] for m in json.load(sys.stdin).get("data", [])))' || true)
	say "the model server answers through the firewall; it lists: ${ids:-nothing}"
	if [ -z "${MODEL:-}" ] && [ -n "$ids" ]; then
		MODEL=${ids%% *}
		sed -i "s|^LOCAL_MODEL=.*|LOCAL_MODEL=$MODEL|" "$here/.env"
	fi
else
	say "WARNING: no answer from $BASE_URL/models from inside the container. Is the server up," \
		"listening on $endpoint (not only 127.0.0.1), and is LOCAL_API_KEY right in $secrets?" \
		"Run setup again once it is."
fi
[ -n "${MODEL:-}" ] || die "no model id: set MODEL=<id> (the server did not list one)"

# Hermes's config lives in its home volume; the key stays in the secrets file (an env var).
inside hermes config set providers.local.base_url "$BASE_URL"
inside hermes config set providers.local.api_key '${LOCAL_API_KEY}'
inside hermes config set providers.local.model "$MODEL"
inside hermes config set model.provider local
inside hermes config set model.default "$MODEL"
if [ -n "${CONTEXT_LENGTH:-}" ]; then inside hermes config set model.context_length "$CONTEXT_LENGTH"; fi
inside hermes config set telemetry.shared_metrics.enabled false
inside hermes config set telemetry.shared_metrics.send false
inside hermes config set terminal.backend local
say "Hermes uses provider 'local' ($BASE_URL, model $MODEL) by default"
say "ready. Try: $here/hermes.sh -z 'Say hello and list the files here'"
say "then:      $here/hermes.sh            (interactive, in tmux for long work)"
