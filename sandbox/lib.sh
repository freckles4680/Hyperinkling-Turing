# Shared by setup.sh (Claude Code) and hermes/setup.sh (Hermes Agent). Sourced, not run.
#
# Nothing in here needs the rest of the repository: the sandbox/ folder works on its own,
# copied anywhere (export.sh), and points at any WORKSPACE folder.

die() { echo "$tag: $*" >&2; [ -z "${log:-}" ] || echo "$tag: log in $log" >&2; exit 1; }
say() { echo "$tag: $*"; }

# sb_load_env FILE KEY...: earlier answers from FILE, for the keys not given again now.
# PROJECT (an older Claude sandbox .env) counts as WORKSPACE.
sb_load_env() {
	local file=$1 key value
	shift
	[ -f "$file" ] || return 0
	while IFS='=' read -r key value; do
		[ "$key" = PROJECT ] && key=WORKSPACE
		case " $* " in *" $key "*) [ -n "${!key+set}" ] || export "$key=$value" ;; esac
	done < <(sed -n 's/^LOCAL_BASE_URL=/BASE_URL=/; s/^LOCAL_MODEL=/MODEL=/; /^[A-Z_]*=/p' "$file")
}

sb_check_host() {
	command -v docker > /dev/null || die "docker is not installed (README.md, step 1)"
	docker compose version > /dev/null 2>&1 || die "the docker compose plugin is missing"
	docker info > /dev/null 2>&1 || die "cannot talk to the Docker daemon (is it running? is ${USER:-your user} in the docker group?)"
	docker info --format '{{json .Runtimes}}' | grep -q nvidia \
		|| die "Docker has no nvidia runtime: install the NVIDIA Container Toolkit and run" \
			"'sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker'"
	nvidia-smi > /dev/null 2>&1 || die "nvidia-smi fails on the host"
}

# sb_workspace SANDBOX_DIR: the folder the agent works in, read-write. WORKSPACE if set;
# else the git checkout that holds the sandbox folder (sandbox/ inside a repository);
# else none: a copy of the sandbox on its own must be told where to work.
sb_workspace() {
	local sandbox=$1 top
	if [ -n "${WORKSPACE:-}" ]; then
		[ -d "$WORKSPACE" ] || die "WORKSPACE $WORKSPACE is not a folder"
		(cd "$WORKSPACE" && pwd -P)
		return
	fi
	top=$(git -C "$sandbox" rev-parse --show-toplevel 2> /dev/null || true)
	if [ -n "$top" ] && [ "$top" != "$sandbox" ]; then
		(cd "$top" && pwd -P)
		return
	fi
	die "set WORKSPACE to the folder the agent works in, e.g. WORKSPACE=~/projects/myrepo $0"
}

# sb_ro_mounts WORKSPACE: fills RO (host:container pairs, read-only) with what the workspace
# needs at the same paths as on the host, and NSYS_BIN. A uv venv (WORKSPACE/venv) links
# to uv's Python outside the workspace and may name a CUDA toolkit in venv/cuda_home; models/
# and hf-cache/ inside the workspace are mounted read-only over the read-write workspace.
# HF_CACHE (outside the workspace) and EXTRA_RO ("path path ...") add more.
sb_ro_mounts() {
	local ws=$1 uv_python cuda_dir="" cuda_src sub path nsys_real
	RO=() NSYS_BIN=
	if [ -x "$ws/venv/bin/python" ]; then
		# Every hop of venv/bin/python's symlink chain (and pyvenv.cfg's home) must exist in
		# the container. uv links through a minor-version folder (cpython-3.14-...) to the real
		# one (cpython-3.14.x-...), so mount the folder that holds all of them.
		uv_python=$(python3 - "$ws" <<-'PY'
			import os, sys
			project = os.path.realpath(sys.argv[1])
			path, hops = os.path.join(project, "venv", "bin", "python"), []
			for _ in range(40):
			    hops.append(path)
			    if not os.path.islink(path):
			        break
			    path = os.path.join(os.path.dirname(path), os.readlink(path))
			hops.append(os.path.realpath(path))
			cfg = os.path.join(project, "venv", "pyvenv.cfg")
			for line in open(cfg) if os.path.exists(cfg) else ():
			    key, _, value = line.partition("=")
			    if key.strip() == "home":
			        hops.append(os.path.join(value.strip(), "python"))
			outside = [os.path.dirname(os.path.dirname(os.path.abspath(h))) for h in hops
			           if not os.path.abspath(h).startswith(project + os.sep)]
			print(os.path.commonpath(outside) if outside else "")
			PY
		)
		case "$uv_python" in
			'') ;; # all inside the workspace
			/usr | /usr/local | /usr/*) say "venv/ uses the system Python ($uv_python): it runs only if the image has the same one" ;;
			/ | /home | "$HOME") say "venv/bin/python's links spread over $uv_python, too much to mount: the venv will not run (send 'namei -l venv/bin/python')" ;;
			*) RO+=("$uv_python:$uv_python") ;;
		esac
		cuda_dir=$(cat "$ws/venv/cuda_home" 2> /dev/null || true)
	else
		say "no $ws/venv: nothing of a Python venv to mount (fine if the work needs none)"
	fi
	if [ -n "$cuda_dir" ]; then
		cuda_src=$(readlink -f "$cuda_dir")
		if [ -x "$cuda_src/bin/nvcc" ]; then RO+=("$cuda_src:$cuda_dir"); else say "no nvcc under $cuda_dir (venv/cuda_home): not mounted"; fi
	fi
	for sub in models hf-cache; do
		if [ -d "$ws/$sub" ]; then RO+=("$ws/$sub:$ws/$sub"); fi
	done
	if [ -n "${HF_CACHE:-}" ]; then
		[ -d "$HF_CACHE" ] || die "HF_CACHE $HF_CACHE is not a folder"
		path=$(readlink -f "$HF_CACHE")
		case "$path/" in "$ws"/*) ;; *) RO+=("$path:$path") ;; esac
	fi
	for path in ${EXTRA_RO:-}; do
		[ -e "$path" ] || die "EXTRA_RO: $path does not exist"
		path=$(readlink -f "$path")
		RO+=("$path:$path")
	done
	# nsys (Nsight Systems, for profiling): inside the mounted toolkit, or its own install.
	if [ -n "$cuda_dir" ] && [ -x "$cuda_dir/bin/nsys" ]; then
		NSYS_BIN=$cuda_dir/bin
	elif command -v nsys > /dev/null; then
		nsys_real=$(readlink -f "$(command -v nsys)")
		path=$(dirname "$(dirname "$nsys_real")")
		RO+=("$path:$path")
		NSYS_BIN=$(dirname "$nsys_real")
	fi
}

# sb_write_mounts FILE SERVICE: a compose override with the workspace and RO.
sb_write_mounts() {
	local file=$1 service=$2 m
	{
		echo "# Written by setup.sh; run it again rather than editing by hand."
		echo "services:"
		echo "  $service:"
		echo "    working_dir: \"$WORKSPACE\""
		echo "    volumes:"
		echo "      - \"$WORKSPACE:$WORKSPACE\""
		for m in ${RO[@]+"${RO[@]}"}; do echo "      - \"$m:ro\""; done
	} > "$file"
}

# sb_base_image: the host's distribution, so that a venv's compiled extensions find the
# same glibc, libstdc++ and compilers in the container. BASE overrides.
sb_base_image() {
	if [ -n "${BASE:-}" ]; then
		echo "$BASE"
		return
	fi
	# shellcheck disable=SC1091
	. /etc/os-release
	case "$ID" in
		ubuntu | debian | fedora) echo "$ID:$VERSION_ID" ;;
		*) die "unknown distribution '$ID': set BASE to a matching image, e.g. BASE=ubuntu:24.04" ;;
	esac
}

# sb_wait_firewall SERVICE: until the entrypoint has set the firewall, or the container stops.
sb_wait_firewall() {
	local service=$1
	for _ in $(seq 30); do
		"${compose[@]}" logs "$service" 2> /dev/null | grep -q 'firewall: outbound limited' && return
		if ! "${compose[@]}" ps --status running -q "$service" | grep -q .; then
			"${compose[@]}" logs "$service" >&2
			die "the container stopped (log above)"
		fi
		sleep 1
	done
}
