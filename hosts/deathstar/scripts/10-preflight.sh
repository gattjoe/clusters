#!/usr/bin/env bash
# Check the box can run Docker + Kata before anything is installed: Ubuntu on
# x86_64, Intel VT-x visible to the OS, and HOST_IP configured on an interface.
# Read-only; changes nothing.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP HOST_FQDN

# shellcheck source=/dev/null
. /etc/os-release
[ "${ID:-}" = ubuntu ] || die "expected Ubuntu, found ${ID:-unknown} (30-docker.sh uses Docker's Ubuntu repo)"
case "${VERSION_ID:-}" in
    24.04|26.04) log "OS: Ubuntu $VERSION_ID" ;;
    *) log "WARNING: Ubuntu ${VERSION_ID:-?} is untested here (expected 24.04 or 26.04 LTS)" ;;
esac

[ "$(uname -m)" = x86_64 ] || die "expected x86_64, found $(uname -m)"
grep -qw vmx /proc/cpuinfo || die "CPU does not expose Intel VT-x (vmx): enable it in the BIOS/UEFI"
if grep -qw hypervisor /proc/cpuinfo; then
    log "WARNING: running under a hypervisor; Kata will need nested virtualization"
fi

grep -qF "inet $HOST_IP/" <<<"$(ip -4 -o addr show)" \
    || die "HOST_IP $HOST_IP is not configured on any interface (see host.env)"

log "preflight OK: x86_64, VT-x present, $HOST_IP configured"
