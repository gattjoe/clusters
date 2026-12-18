#!/usr/bin/env bash
# Shared helpers for hosts/*/scripts. Source, don't execute.

DRY_RUN="${DRY_RUN:-0}"

log() { printf '[%s] %s\n' "$(basename "${0:-hosts}")" "$*"; }

die() { log "ERROR: $*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "must run as root"; }

# require_var NAME... : fail unless each variable is set and non-empty.
require_var() {
    local v
    for v in "$@"; do
        [ -n "${!v:-}" ] || die "$v is not set (see host.env)"
    done
}

# run CMD... : execute, or just print under DRY_RUN=1.
run() {
    if [ "$DRY_RUN" = 1 ]; then log "[dry-run] $*"; else "$@"; fi
}

# apt_install PKG... : install whichever of the packages are missing.
apt_install() {
    local p missing=()
    for p in "$@"; do
        if ! dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -qx 'install ok installed'; then
            missing+=("$p")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        run apt-get update -q
        run env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}"
    fi
}

# install_file SRC DEST [MODE] : copy only if content differs. Returns 0 if
# changed, 1 if already up to date (so callers can trigger reloads).
install_file() {
    local src="$1" dest="$2" mode="${3:-0644}"
    if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
        log "up to date: $dest"
        return 1
    fi
    run install -D -m "$mode" "$src" "$dest"
    log "installed: $dest"
}
