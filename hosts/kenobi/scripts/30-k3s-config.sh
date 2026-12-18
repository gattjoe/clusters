#!/usr/bin/env bash
# Stage everything k3s needs to join the merged cluster as the third server: sysctls for
# protect-kernel-defaults, the audit policy + log dir, and /etc/rancher/k3s/config.yaml.
# Does NOT install or start k3s and does NOT create the join token (see README, "Join").
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root

f="$HOST_DIR/files"

# stage SRC DEST MODE: install_file reports "installed" even when the copy failed, and its
# 0/1 status means changed/unchanged, so check the result by content instead.
stage() {
    install_file "$1" "$2" "$3" || true
    [ "$DRY_RUN" = 1 ] || cmp -s "$1" "$2" || die "failed to stage $2"
}

stage "$f/etc/sysctl.d/90-kubelet.conf" /etc/sysctl.d/90-kubelet.conf 0644
run sysctl -q -p /etc/sysctl.d/90-kubelet.conf

run install -d -m 0700 /var/log/k3s
# create the k3s data dirs with k3s's own modes (install -D would make them 0755)
run install -d -m 0755 /var/lib/rancher/k3s
run install -d -m 0700 /var/lib/rancher/k3s/server
stage "$f/var/lib/rancher/k3s/server/audit.yaml" /var/lib/rancher/k3s/server/audit.yaml 0600
stage "$f/etc/rancher/k3s/config.yaml" /etc/rancher/k3s/config.yaml 0600

if [ ! -s /etc/rancher/k3s/join-token ]; then
    log "WARNING: /etc/rancher/k3s/join-token is missing; create it before starting k3s (README, Join)"
fi
