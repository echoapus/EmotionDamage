#!/usr/bin/env bash
# Run a command confined to the project. Usage: run.sh <dir> <rw|ro> <cmd...>
# rw: <dir> is writable. Always writable: the LLM CLIs' own state and a private /tmp. All else read-only.
# $HOME is replaced by an empty tmpfs, so credentials (~/.config/gh, ~/.ssh, ~/.claude) are not visible.
# No network except the allowlist proxy reached through a unix socket (see proxy.py).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
project="$(dirname "$here")"
wd="$(realpath "$1")"; access="$2"; shift 2
case "$wd/" in "$project"/*) ;; *) echo "run.sh: $wd is outside $project" >&2; exit 2;; esac

args=(--ro-bind / / --dev /dev --proc /proc --tmpfs /tmp
  --tmpfs "$HOME"
  --ro-bind "$HOME/.local/bin" "$HOME/.local/bin"
  --ro-bind "$HOME/.gitconfig" "$HOME/.gitconfig"
  --ro-bind "$project" "$project"
  --unsetenv GH_TOKEN --unsetenv GITHUB_TOKEN --unsetenv SSH_AUTH_SOCK
  --unshare-pid --die-with-parent --chdir "$wd")
# LLM exception: each CLI's own login and conversation state.
for d in .gemini .config/antigravity .codex; do
  [ -d "$HOME/$d" ] && args+=(--bind "$HOME/$d" "$HOME/$d")
done

if [ "$access" = rw ]; then
  # Writes only inside an agent worktree, never the main checkout.
  case "$wd/" in "$project/.worktrees/"?*/*) ;; *) echo "run.sh: rw refused outside .worktrees/ ($wd)" >&2; exit 2;; esac
  args+=(--bind "$wd" "$wd")
fi

# Runner scratch (e.g. codex -o output file): callers set TMPDIR here so it stays in the project.
mkdir -p "$project/.agent-state/tmp"
args+=(--bind "$project/.agent-state/tmp" "$project/.agent-state/tmp")

sock="$project/.agent-state/proxy.sock"
[ -S "$sock" ] || { echo "run.sh: proxy not running; start: python3 -I .sandbox/proxy.py serve" >&2; exit 2; }
args+=(--unshare-net --ro-bind "$sock" /tmp/llm-proxy.sock
  --setenv HTTPS_PROXY http://127.0.0.1:8888 --setenv HTTP_PROXY http://127.0.0.1:8888
  --setenv https_proxy http://127.0.0.1:8888 --setenv http_proxy http://127.0.0.1:8888)
exec bwrap "${args[@]}" bash -c 'python3 -I "$0" forward & sleep 0.3; exec "$@"' "$here/proxy.py" "$@"
