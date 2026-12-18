#!/usr/bin/env bash
# Disable IPv6 on the host (runtime + persisted via /etc/sysctl.d).
# The APP VLAN hosts have no working IPv6 route; resolvers prefer AAAA records, so dual-stack
# destinations (e.g. cdn01.quay.io) hang until timeout and containerd image
# pulls fail with DeadlineExceeded.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root

src="$HOST_DIR/files/etc/sysctl.d/60-disable-ipv6.conf"
dest=/etc/sysctl.d/60-disable-ipv6.conf

# Persist, then apply. Apply even when the file is unchanged if the runtime
# value drifted (e.g. the file was installed but never loaded).
changed=0
install_file "$src" "$dest" 0644 && changed=1

# Kernel booted with ipv6.disable=1 (or no IPv6 module): /proc/sys/net/ipv6 does not exist, so sysctl -p would
# fail on the missing keys and abort the install under set -e. The goal is already met.
if [ ! -d /proc/sys/net/ipv6 ]; then
    log "IPv6 already disabled at kernel level (no /proc/sys/net/ipv6); nothing to apply"
    exit 0
fi

if [ "$changed" = 1 ] || [ "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)" != 1 ]; then
    run sysctl -q -p "$dest"
    log "applied $dest"
else
    log "IPv6 already disabled"
fi
