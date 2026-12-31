#!/usr/bin/env bash
# Make the host resolve through its DHCP nameserver (the UDM), not a local stub.
# k3s runs blocky's service load balancer on every node with hostPort 53. Its DNAT matches any local
# address, including the systemd-resolved stub (127.0.0.53), so host lookups can end up at blocky. The
# UDM then never sees them, its domain-based egress rules learn no addresses, and apt/containerd are blocked.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root

# Overridable for testing only.
target="${RESOLV_TARGET:-/run/systemd/resolve/resolv.conf}"
link="${RESOLV_LINK:-/etc/resolv.conf}"

# nameservers FILE : the nameserver addresses in FILE, on one line.
nameservers() { awk '$1=="nameserver"{printf "%s ", $2}' "$1" 2>/dev/null || true; }

current="$(nameservers "$link")"
case " $current" in
    *" 127."*) ;;
    "  "|" ") die "no nameserver in $link; fix the host's DNS first" ;;
    *) log "no local stub in $link (nameserver: $current); nothing to do"; exit 0 ;;
esac

# Switching to a file without a real upstream would leave the host with no DNS.
upstream="$(nameservers "$target")"
case " $upstream" in
    " "|*" 127."*) die "no usable upstream nameserver in $target; leaving $link alone" ;;
esac
run ln -sfn "$target" "$link"
log "$link -> $target (nameserver: $upstream)"
