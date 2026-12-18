#!/usr/bin/env bash
# Install Kata Containers (Go runtime, static release) under /opt/kata and size
# its worker VMs. Docker is pointed at it in 70-docker-daemon.sh.
#
# Kata 4.x made the Rust runtime the default, but Kata's Docker guide still
# uses the Go runtime from the kata-go-static package (needs >= 3.29.0 with
# Docker 26+). The Go runtime is maintained until at least Kata 5.0.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var KATA_VERSION KATA_SHA256 KATA_VCPUS KATA_MEMORY_MB
[[ "$KATA_VCPUS" =~ ^[1-9][0-9]*$ ]] || die "KATA_VCPUS must be a positive integer"
if ! [[ "$KATA_MEMORY_MB" =~ ^[0-9]+$ ]] || [ "$KATA_MEMORY_MB" -lt 512 ]; then
    die "KATA_MEMORY_MB must be an integer >= 512"
fi

apt_install curl zstd

# Kernel modules: persist, then load whatever is missing.
install_file "$HOST_DIR/files/etc/modules-load.d/kata.conf" /etc/modules-load.d/kata.conf 0644 || true
for m in kvm_intel vhost_net vhost_vsock; do
    if ! grep -q "^$m " /proc/modules; then
        run modprobe "$m"
    fi
done
if [ "$DRY_RUN" != 1 ] && [ ! -c /dev/kvm ]; then
    die "/dev/kvm missing after loading kvm_intel: check that VT-x is enabled in the BIOS/UEFI"
fi

# Install or upgrade /opt/kata. The tarball unpacks to ./opt/kata/...
current="$(cat /opt/kata/VERSION 2>/dev/null || true)"
if [ "$current" = "$KATA_VERSION" ]; then
    log "Kata $KATA_VERSION already installed"
else
    url="https://github.com/kata-containers/kata-containers/releases/download/$KATA_VERSION/kata-go-static-$KATA_VERSION-amd64.tar.zst"
    log "installing Kata $KATA_VERSION (currently: ${current:-none}); the download is about 1.4 GB"
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] would download $url, check its sha256 and unpack it to /opt/kata"
    else
        tmp="$(mktemp -d /var/tmp/kata.XXXXXX)"
        trap 'rm -rf "$tmp"' EXIT
        curl -fL --retry 3 --progress-bar -o "$tmp/kata.tar.zst" "$url"
        echo "$KATA_SHA256  $tmp/kata.tar.zst" | sha256sum -c --quiet - \
            || die "sha256 mismatch for $url (update KATA_SHA256 in host.env only if you trust the new file)"
        tar --zstd -xf "$tmp/kata.tar.zst" -C "$tmp" ./opt/kata
        got="$(cat "$tmp/opt/kata/VERSION")"
        [ "$got" = "$KATA_VERSION" ] || die "tarball contains Kata $got, expected $KATA_VERSION"
        if [ -d /opt/kata ]; then
            mv /opt/kata "/opt/kata.old-${current:-unknown}"
            log "kept the previous install at /opt/kata.old-${current:-unknown} (delete once workers run fine)"
        fi
        mv "$tmp/opt/kata" /opt/kata
        log "installed Kata $KATA_VERSION to /opt/kata"
    fi
fi

# /etc/kata-containers/configuration.toml = the release's QEMU defaults with
# our VM size. Regenerated from the installed release on every run, so an
# upgrade picks up new defaults.
defaults=/opt/kata/share/defaults/kata-containers/configuration-qemu.toml
if [ ! -f "$defaults" ]; then
    [ "$DRY_RUN" = 1 ] || die "$defaults missing"
    log "[dry-run] would write /etc/kata-containers/configuration.toml ($KATA_VCPUS vCPU, $KATA_MEMORY_MB MiB)"
else
    cfg="$(mktemp)"
    sed -E -e "s/^default_vcpus = .*/default_vcpus = $KATA_VCPUS/" \
           -e "s/^default_memory = .*/default_memory = $KATA_MEMORY_MB/" "$defaults" >"$cfg"
    grep -qx "default_vcpus = $KATA_VCPUS" "$cfg" || die "default_vcpus not found in $defaults"
    grep -qx "default_memory = $KATA_MEMORY_MB" "$cfg" || die "default_memory not found in $defaults"
    install_file "$cfg" /etc/kata-containers/configuration.toml 0644 || true
    rm -f "$cfg"
fi

if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] would run kata-runtime check"
else
    /opt/kata/bin/kata-runtime check || die "kata-runtime check failed (see output above)"
fi
