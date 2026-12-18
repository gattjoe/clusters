#!/usr/bin/env bash
# End-to-end check: containers run in Kata VMs by default, get a network, and
# the TLS API accepts the PentAGI client cert and refuses connections without
# one. Pulls busybox from Docker Hub. Changes nothing (skipped under --dry-run).
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP DOCKER_API_PORT
if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] skipping smoke test"
    exit 0
fi

img=busybox:stable

rt="$(docker info --format '{{.DefaultRuntime}}')"
[ "$rt" = kata ] || die "default runtime is '$rt', expected kata"

host_kernel="$(uname -r)"
guest_kernel="$(docker run --rm "$img" uname -r)"
[ "$guest_kernel" != "$host_kernel" ] \
    || die "container sees the host kernel ($host_kernel): it is not running in a Kata VM"
log "Kata OK: guest kernel $guest_kernel (host $host_kernel)"
log "worker VM size: $(docker run --rm "$img" sh -c 'echo "$(nproc) vCPU, $(awk "/MemTotal/{print int(\$2/1024)}" /proc/meminfo) MiB"')"

# Docker creates the veth after the runtime creates the sandbox, and Kata
# hotplugs it into the VM a moment later, so a command run the instant the
# container starts can see only lo. Wait for eth0 (up to ~20 s) before failing.
docker run --rm "$img" sh -c '
    for _ in $(seq 1 20); do
        ip -4 addr show eth0 2>/dev/null | grep -q "inet " && exit 0
        sleep 1
    done
    exit 1' \
    || die "container has no IPv4 address on eth0 after 20 s (Kata networking)"
log "container networking OK"

c=/root/pentagi-docker-client
ver="$(docker --tlsverify --tlscacert "$c/ca.pem" --tlscert "$c/cert.pem" --tlskey "$c/key.pem" \
    -H "tcp://$HOST_IP:$DOCKER_API_PORT" version --format '{{.Server.Version}}')" \
    || die "TLS API refused the client bundle in $c"
log "TLS API OK with the client cert (Docker $ver)"

if curl -sk --max-time 5 "https://$HOST_IP:$DOCKER_API_PORT/_ping" >/dev/null 2>&1; then
    die "TLS API answered a client without a certificate"
fi
log "TLS API refuses clients without a certificate"
log "smoke test passed"
