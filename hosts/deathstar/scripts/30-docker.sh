#!/usr/bin/env bash
# Install Docker Engine from Docker's own apt repo (not Ubuntu's docker.io),
# removing distro packages that conflict with it first. The repo key is
# checked against Docker's published fingerprint before it is trusted.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root

# Docker's release signing key (docs.docker.com/engine/install/ubuntu).
DOCKER_KEY_FPR='9DC858229FC7DD38854AE2D88D81803C0EBFCD88'

# shellcheck source=/dev/null
. /etc/os-release
codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
[ -n "$codename" ] || die "cannot tell the Ubuntu codename from /etc/os-release"

apt_install ca-certificates curl gnupg

# Distro packages that clash with docker-ce / containerd.io.
conflicts=()
for p in docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc; do
    if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -qx 'install ok installed'; then
        conflicts+=("$p")
    fi
done
if [ "${#conflicts[@]}" -gt 0 ]; then
    log "removing conflicting packages: ${conflicts[*]}"
    run env DEBIAN_FRONTEND=noninteractive apt-get remove -y "${conflicts[@]}"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "$tmp/docker.asc"
fpr="$(gpg --show-keys --with-colons "$tmp/docker.asc" 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
[ "$fpr" = "$DOCKER_KEY_FPR" ] || die "Docker repo key fingerprint is '$fpr', expected $DOCKER_KEY_FPR"

cat >"$tmp/docker.sources" <<EOF
# Managed by hosts/deathstar/scripts/30-docker.sh
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

repo_changed=0
install_file "$tmp/docker.asc" /etc/apt/keyrings/docker.asc 0644 && repo_changed=1
install_file "$tmp/docker.sources" /etc/apt/sources.list.d/docker.sources 0644 && repo_changed=1
if [ "$repo_changed" = 1 ]; then
    run apt-get update -q
fi

apt_install docker-ce docker-ce-cli containerd.io
run systemctl enable --now docker
log "docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'not running yet')"
