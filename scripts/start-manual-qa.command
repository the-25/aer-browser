#!/bin/zsh
set -eu
repo_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
exec /usr/bin/python3 "$repo_dir/scripts/manual-qa-server.py" "$@"
