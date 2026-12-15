# Hermes Agent on the 2080 Ti box, sandboxed, with the GPU

This runs [Hermes Agent](https://github.com/NousResearch/hermes-agent) (Nous Research's
open-source agent) in a Docker container built the same way as the Claude Code sandbox
(`../README.md`): it has the GPU, one workspace folder, your uid without any root
powers, and an outbound allowlist. Hermes talks to your local model server by default, or to a
cloud provider for a run that needs the GPU free.

```
BASE_URL=http://<server address>:<port>/v1 sandbox/hermes/setup.sh   # once: build, check, configure
sandbox/hermes/hermes.sh                                           # Hermes, interactive
sandbox/hermes/hermes.sh --provider openrouter -m anthropic/claude-sonnet-4.5   # cloud model
```

Setup writes one file to share if something fails: `sandbox/hermes/setup.txt`.

This folder does not need the rest of the repository: copy the whole `sandbox/` folder anywhere
with `sandbox/export.sh <dest>` and set `WORKSPACE` (see "Standalone" in `../README.md`).

## What it can reach

| | In the sandbox | Not in reach |
|---|---|---|
| Files | the workspace (`WORKSPACE`; default: the git checkout that holds `sandbox/`) read-write at its host path; `models/`, `hf-cache/`, the venv's uv Python and CUDA toolkit read-only; anything in `EXTRA_RO` read-only | your home, `~/.ssh`, git credentials, the Docker socket, other disks |
| Network | loopback, DNS, the model server's host and port only, HTTPS to the cloud provider (`CLOUD_DOMAINS`, default `openrouter.ai`) and to `ALLOW_DOMAINS` | GitHub, PyPI, Hugging Face, the web, your LAN and Tailscale peers (except the model server's port) |
| Ports | none published | |
| Privileges | your uid, no capabilities, no sudo | the firewall (only root at container start sets it) |
| GPU | the card, through the NVIDIA Container Toolkit | |
| Memory | 26 GB of your 32 (`MEM_LIMIT`) | |

Hermes runs its commands with its `local` terminal backend, which here means inside this
container. Its own approval prompts still apply; `--yolo` turns them off, which is reasonable
in here and nowhere else. Hermes can read every file of the workspace, so keep secrets out of
it: the keys live in `~/.config/hyperinkling-sandbox/hermes.env`, outside it. Its web, browser
and messaging tools have no network to use unless you open hosts for them.

## Steps

### 1. Docker and the NVIDIA Container Toolkit

Already done if the Claude Code sandbox works (`../README.md`, step 1). Check with
`docker run --rm --gpus all ubuntu:24.04 nvidia-smi`.

### 2. The model server

Hermes needs a model that does tool calls (vLLM: `--enable-auto-tool-choice` and a
`--tool-call-parser`) with at least 64k tokens of context. The container reaches the server at:

- the address it listens on, if that is your Tailscale or LAN IP:
  `BASE_URL=http://$(tailscale ip -4):8080/v1`
- or, for a server bound to `0.0.0.0`: `BASE_URL=http://host.docker.internal:8080/v1`

A server bound to `127.0.0.1` only cannot be reached from any container; setup says so.

### 3. Keys

Setup makes `~/.config/hyperinkling-sandbox/hermes.env` (mode 600) on its first run. Put the
server's key in it, and a cloud key if you want one:

```
LOCAL_API_KEY=<the server's API_KEY, or empty>
OPENROUTER_API_KEY=sk-or-...
```

### 4. Build, check, configure

```bash
cd /mnt/wdblack/ai_dev/projects/hyperinkling
git pull
BASE_URL=http://$(tailscale ip -4):8080/v1 sandbox/hermes/setup.sh
```

It checks Docker and the nvidia runtime, builds the image (Hermes's installer downloads about
2.8 GB: its own Python, Node, uv, ripgrep and ffmpeg), starts the container, and checks from
inside: the GPU is visible, the workspace's venv runs (a warning only), the agent has your
uid, `example.com` is refused, Hermes starts, and the model server answers through the
firewall. Then it points Hermes at the server: provider `local`, the first model it lists.
Later runs keep the last settings. Options, as environment variables:

- `MODEL=<id>` picks the model; `CONTEXT_LENGTH=131072` if Hermes cannot detect the window.
- `WORKSPACE=/path` works in another folder instead of the repository that holds `sandbox/`
  (required for a standalone copy).
- `HF_CACHE=/path` mounts a Hugging Face cache outside the workspace read-only.
- `CLOUD_DOMAINS="api.anthropic.com"` for another cloud provider (`""`: local only).
- `ALLOW_DOMAINS="pypi.org files.pythonhosted.org"` opens more hosts.
- `EXTRA_RO="/path/a /path/b"` mounts more folders read-only.
- `MEM_LIMIT=24g`, `EXTRA_PACKAGES=gcc15-c++`, `REBUILD=1`.

### 5. Use it

```bash
sandbox/hermes/hermes.sh -z "Run tests/test_fp16.py and tell me what fails"   # one shot
tmux new -s hermes
sandbox/hermes/hermes.sh                     # interactive, on the local model
```

It starts in the folder you run it from when that is inside the workspace. `hermes.sh shell`
gives a shell in the sandbox, `hermes.sh down` stops the container. Everything Hermes keeps
(config, memory, skills, sessions) is in the `hyperinkling-hermes_hermes-home` volume.

### Local model or cloud, per run

The card holds one engine at a time. While your model server is loaded, Hermes can edit and
run CPU work, but GPU tests, benchmarks or a second server will not fit. For a run that needs
the GPU, stop the model server and use the cloud:

```bash
sandbox/hermes/hermes.sh --provider openrouter -m anthropic/claude-sonnet-4.5
```

Both are always allowed through the firewall, so switching needs no restart. `hermes model`
inside changes the default.

### Update Hermes

```bash
sandbox/hermes/hermes.sh update
```

The firewall stops Hermes from updating itself. This stops the container and runs
`hermes update` in a throwaway container that has the open network and Hermes's own home
volume, but no workspace, no GPU and no keys. `REBUILD=1 setup.sh` alone does not update an
existing home volume; `docker volume rm hyperinkling-hermes_hermes-home` starts over from the
image (it deletes Hermes's memory and sessions).

## If the model server does not answer

Setup warns, rather than stops, when `$BASE_URL/models` does not answer from inside. In order:

1. Is it up, and does it answer on the host: `curl $BASE_URL/models -H "Authorization: Bearer <key>"`?
2. Is it listening on that address, not only on `127.0.0.1` (`ss -ltn`)?
3. The host firewall: on Fedora, firewalld may refuse the docker zone. Allow the port for it:
   `sudo firewall-cmd --zone=docker --add-port=8080/tcp --permanent && sudo firewall-cmd --reload`.
4. The key: `LOCAL_API_KEY` in `~/.config/hyperinkling-sandbox/hermes.env`, then
   `sandbox/hermes/hermes.sh down` and run setup again.

## Tested, and not

Tested in a cloud session, with a stub OpenAI-compatible server and no real GPU (a fake
`nvidia-smi`): the image builds on `ubuntu:24.04` with Hermes v1.0.3, setup runs to the end,
the firewall lets the model server's port through and refuses another port on the same host
and `example.com`, the agent has the host user's uid, and `hermes.sh -z` sent a chat with
Hermes's 18 tools to the stub, with the key from the secrets file, and printed the answer.

Not tested: the GPU in this container, the Fedora image, your model server, the Tailscale
address from inside a container, `hermes.sh update`, and OpenRouter (that session could not
reach it).
