#!/usr/bin/env bash
# Run every hosts/deathstar/scripts/NN-*.sh in order. Usage: install.sh [--dry-run]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "${1:-}" in
    "") ;;
    --dry-run) export DRY_RUN=1 ;;
    *) echo "usage: install.sh [--dry-run]" >&2; exit 2 ;;
esac
[ $# -le 1 ] || { echo "usage: install.sh [--dry-run]" >&2; exit 2; }

# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
need_root

set -a
# shellcheck source=host.env
. "$HERE/host.env"
set +a
export HOST_DIR="$HERE"

for script in "$HERE"/scripts/[0-9][0-9]-*.sh; do
    log "==> $(basename "$script")"
    bash "$script"
done
