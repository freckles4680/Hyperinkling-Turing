#!/bin/bash
# Run Hermes Agent in its sandbox, as the agent user, in the folder you are in when that is
# inside the workspace (else the workspace itself). The container starts if it is not running.
#
#   sandbox/hermes/hermes.sh                       # Hermes, interactive, on the local model
#   sandbox/hermes/hermes.sh -z "fix the failing test in tests/test_x.py"    # one shot
#   sandbox/hermes/hermes.sh --provider openrouter -m anthropic/claude-sonnet-4.5
#                                                  # a cloud model: the GPU stays free
#   sandbox/hermes/hermes.sh --yolo                # no approval prompts (fine in here only)
#   sandbox/hermes/hermes.sh shell                 # bash in the sandbox
#   sandbox/hermes/hermes.sh up | down | logs      # the container itself
#   sandbox/hermes/hermes.sh update                # update Hermes (stops the container)
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ -f "$here/.env" ] && [ -f "$here/compose.mounts.yml" ] || { echo "hermes: run sandbox/hermes/setup.sh first" >&2; exit 1; }
compose=(docker compose -f "$here/compose.yml" -f "$here/compose.mounts.yml")
case "${1:-}" in
	up) exec "${compose[@]}" up -d ;;
	down) exec "${compose[@]}" down ;;
	logs) exec "${compose[@]}" logs hermes ;;
	update)
		# Hermes updates itself from GitHub and PyPI, which the firewall refuses. So this runs
		# `hermes update` in a throwaway container with the open network but nothing else:
		# no workspace, no GPU, no keys; only Hermes's own home volume.
		"${compose[@]}" down
		volume=$("${compose[@]}" config --format json | python3 -c 'import json, sys; print(json.load(sys.stdin)["volumes"]["hermes-home"]["name"])')
		exec docker run --rm -u "$(id -u):$(id -g)" -v "$volume:/home/agent" -e HOME=/home/agent \
			--entrypoint /home/agent/.local/bin/hermes hyperinkling-hermes:latest update ;;
esac
if ! "${compose[@]}" ps --status running -q hermes | grep -q .; then
	"${compose[@]}" up -d
	for _ in $(seq 30); do
		"${compose[@]}" logs hermes 2> /dev/null | grep -q 'firewall: outbound limited' && break
		sleep 1
	done
fi
workspace=$(sed -n 's/^WORKSPACE=//p' "$here/.env")
dir=$(pwd -P)
case "$dir/" in "$workspace"/*) ;; *) dir=$workspace ;; esac
tty=()
[ -t 0 ] && [ -t 1 ] || tty=(-T)
if [ "${1:-}" = shell ]; then
	shift
	set -- bash "$@"
else
	set -- hermes "$@"
fi
exec "${compose[@]}" exec ${tty[@]+"${tty[@]}"} -u agent -w "$dir" hermes "$@"
