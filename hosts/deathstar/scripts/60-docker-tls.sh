#!/usr/bin/env bash
# Mutual-TLS material for the Docker API, generated on the host (never in git):
#   /etc/docker/tls/            CA, CA key, server cert/key   (dockerd)
#   /root/pentagi-docker-client/ ca.pem, cert.pem, key.pem    (PentAGI; seal it)
# Reissues the server cert when it is missing, not signed by the CA, near
# expiry, or its names/IP changed; the client cert on the same rules minus the
# names. A new client cert must be resealed for Vader (README).
#
# The CA key can mint client certs, and a client cert is root on this host:
# guard /etc/docker/tls/ca-key.pem and the client bundle accordingly.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP HOST_FQDN DOCKER_TLS_DAYS
[[ "$DOCKER_TLS_DAYS" =~ ^[1-9][0-9]*$ ]] || die "DOCKER_TLS_DAYS must be a positive integer"

apt_install openssl

tls=/etc/docker/tls
client=/root/pentagi-docker-client
short="${HOST_FQDN%%.*}"
want_san="DNS:$HOST_FQDN, DNS:$short, IP Address:$HOST_IP"
renew=$((30 * 86400))

san_of() { openssl x509 -noout -ext subjectAltName -in "$1" 2>/dev/null | sed -n '2s/^ *//p'; }
signed() { openssl verify -CAfile "$tls/ca.pem" "$1" >/dev/null 2>&1; }
fresh() { openssl x509 -checkend "$renew" -noout -in "$1" >/dev/null 2>&1; }

# --- decide ----------------------------------------------------------------
ca_new=0
if [ ! -s "$tls/ca.pem" ] || [ ! -s "$tls/ca-key.pem" ]; then
    if [ -e "$tls/ca.pem" ] || [ -e "$tls/ca-key.pem" ]; then
        die "incomplete CA in $tls (only one of ca.pem / ca-key.pem); move it aside by hand"
    fi
    ca_new=1
fi

server_why=""
if [ "$ca_new" = 1 ]; then server_why="new CA"
elif [ ! -s "$tls/server-cert.pem" ] || [ ! -s "$tls/server-key.pem" ]; then server_why="missing"
elif ! signed "$tls/server-cert.pem"; then server_why="not signed by the current CA"
elif ! fresh "$tls/server-cert.pem"; then server_why="expires within 30 days"
elif [ "$(san_of "$tls/server-cert.pem")" != "$want_san" ]; then server_why="names/IP changed"
fi

client_why=""
if [ "$ca_new" = 1 ]; then client_why="new CA"
elif [ ! -s "$client/cert.pem" ] || [ ! -s "$client/key.pem" ]; then client_why="missing"
elif ! signed "$client/cert.pem"; then client_why="not signed by the current CA"
elif ! fresh "$client/cert.pem"; then client_why="expires within 30 days"
fi

if [ "$DRY_RUN" = 1 ]; then
    [ "$ca_new" = 1 ] && log "[dry-run] would create a CA in $tls"
    [ -n "$server_why" ] && log "[dry-run] would issue the server cert ($server_why) for $want_san"
    [ -n "$client_why" ] && log "[dry-run] would issue the client cert ($client_why) in $client"
    log "[dry-run] TLS check done"
    exit 0
fi

# --- act -------------------------------------------------------------------
umask 077
install -d -m 0700 "$tls" "$client"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

newkey() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1"; }

# issue CN EXTFILE KEY_OUT CERT_OUT
issue() {
    local cn="$1" ext="$2" key="$3" cert="$4"
    newkey "$work/key.pem"
    openssl req -new -key "$work/key.pem" -subj "/CN=$cn" -out "$work/req.csr"
    openssl x509 -req -in "$work/req.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca-key.pem" \
        -set_serial "0x$(openssl rand -hex 15)" -days "$DOCKER_TLS_DAYS" -sha256 \
        -extfile "$ext" -out "$work/cert.pem" 2>/dev/null
    install -m 0600 "$work/key.pem" "$key"
    install -m 0644 "$work/cert.pem" "$cert"
}

if [ "$ca_new" = 1 ]; then
    newkey "$work/ca-key.pem"
    openssl req -x509 -new -key "$work/ca-key.pem" -sha256 -days 3650 \
        -subj "/CN=$short Docker API CA" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$work/ca.pem"
    install -m 0600 "$work/ca-key.pem" "$tls/ca-key.pem"
    install -m 0644 "$work/ca.pem" "$tls/ca.pem"
    log "created CA $tls/ca.pem (valid 10 years)"
elif ! openssl x509 -checkend $((365 * 86400)) -noout -in "$tls/ca.pem" >/dev/null; then
    log "WARNING: the CA expires within a year; plan a rotation (move $tls aside, re-run, reseal)"
fi

if [ -n "$server_why" ]; then
    cat >"$work/server.ext" <<EOF
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:$HOST_FQDN, DNS:$short, IP:$HOST_IP
EOF
    issue "$HOST_FQDN" "$work/server.ext" "$tls/server-key.pem" "$tls/server-cert.pem"
    log "issued server cert ($server_why): $want_san"
    # dockerd reads its cert at start. live-restore keeps workers running.
    if systemctl is-active --quiet docker 2>/dev/null && grep -q '"tlscert"' /etc/docker/daemon.json 2>/dev/null; then
        systemctl restart docker
        log "restarted docker to load the new server cert"
    fi
else
    log "server cert OK ($(openssl x509 -noout -enddate -in "$tls/server-cert.pem"))"
fi

if [ -n "$client_why" ]; then
    cat >"$work/client.ext" <<EOF
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
EOF
    issue pentagi "$work/client.ext" "$client/key.pem" "$client/cert.pem"
    log "issued client cert ($client_why) in $client: seal it for Vader (README, step 3)"
else
    log "client cert OK ($(openssl x509 -noout -enddate -in "$client/cert.pem"))"
fi
# Keep the bundle's CA copy current (Docker clients expect ca.pem beside the pair).
install_file "$tls/ca.pem" "$client/ca.pem" 0644 || true
