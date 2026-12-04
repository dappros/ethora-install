#!/bin/bash
#
# Checks that deploy/.deploy.env loads as a shell file, the way every deploy
# script loads it (`set -e; source`). A value that breaks the file - a private
# key written with real line breaks, an unbalanced quote - used to show up only
# as a later script dying mid-run: on prod, 2026-11-20, the ejabberd render
# died on such a file behind update.sh's "|| true", and the chat server was
# recreated on the repository default config. Run right after the file is
# (re)written; exits 1 with the shell's first complaint.
#
#   check-deploy-env.sh [path]     default: deploy/.deploy.env next to this script
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${1:-$(cd "$SCRIPT_DIR/.." && pwd)/.deploy.env}"

if [ ! -f "$ENV_FILE" ]; then
  echo "[ERROR] $ENV_FILE is missing" >&2
  exit 1
fi

# A clean shell, so nothing already exported hides a problem; the file's own
# output is dropped, only the shell's complaints are kept. Values are never
# printed.
if err="$(bash -c 'set -e; set -a; source "$1" >/dev/null' _ "$ENV_FILE" 2>&1)"; then
  exit 0
fi
first="$(printf '%s\n' "$err" | grep -v '^[[:space:]]*$' | head -1)"
echo "[ERROR] $ENV_FILE does not load as a shell file; stopping before any service is touched." >&2
echo "[ERROR]   ${first:-no error text}" >&2
echo "[ERROR]   Usual causes: a value written with real line breaks (a private key pasted as a YAML block), or an unbalanced quote." >&2
echo "[ERROR]   Open the file at that line, fix or remove the broken value (the next run rewrites it from deploy.yml), then run again." >&2
exit 1
