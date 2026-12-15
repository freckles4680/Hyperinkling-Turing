#!/bin/bash
# Copy the sandbox folder somewhere else, to use it without the rest of the repository: the
# scripts, Dockerfiles and docs, not this machine's settings (.env, compose.mounts.yml, logs).
#
#   sandbox/export.sh ~/agent-sandbox
#   WORKSPACE=~/projects/myrepo ~/agent-sandbox/setup.sh                  # Claude Code
#   WORKSPACE=~/projects/myrepo BASE_URL=http://<server>:8080/v1 ~/agent-sandbox/hermes/setup.sh
#
# Both agents keep their Docker images, home volumes and secrets files under the same names,
# so a copy picks up an existing login and Hermes's memory.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ $# -eq 1 ] || { echo "usage: $0 <destination folder>" >&2; exit 2; }
dest=$1
if [ -e "$dest" ] && [ -n "$(ls -A "$dest" 2> /dev/null)" ]; then
	echo "export: $dest exists and is not empty" >&2
	exit 1
fi
mkdir -p "$dest"
tar -C "$here" --exclude=.env --exclude=compose.mounts.yml --exclude=setup.txt --exclude=.empty \
	-cf - . | tar -C "$dest" -xf -
echo "export: copied to $(cd "$dest" && pwd). Next:"
echo "  WORKSPACE=<folder to work in> $dest/setup.sh            # Claude Code"
echo "  WORKSPACE=<folder> BASE_URL=http://<server>:<port>/v1 $dest/hermes/setup.sh   # Hermes"
