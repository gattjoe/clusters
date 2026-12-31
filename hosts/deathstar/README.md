# Deathstar host config

Host setup for Deathstar, the Docker host that runs PentAGI's worker containers
(nmap, Kali tooling, ...). PentAGI's control plane runs on Vader (`pentagi/` in pathfinder) and
drives this daemon over mutual TLS (`DOCKER_HOST=tcp://<HOST_IP>:2376`). Every
container here runs in a **Kata Containers** VM: Kata is Docker's default runtime
on this host, and PentAGI never asks for another one. Run on the host as root.

Target: Intel x86_64, bare metal, Ubuntu Server 26.04 LTS (24.04 also works).

## Before you start

1. BIOS/UEFI: Intel VT-x **on**. VT-d is only needed for device passthrough.
2. Install Ubuntu Server (minimal) and give the host a static IP; reserve it in UniFi.
3. UDM egress for the host (domain-based, like the K3s hosts): `download.docker.com`,
   Docker Hub (`registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`),
   `github.com` and `release-assets.githubusercontent.com` (the Kata release, about 1.4 GB),
   and the Ubuntu archive.
4. Allow Vader -> Deathstar `:2376` on the UDM if the two are on different VLANs.

## Quick start

```bash
git clone <repo-url> pathfinder && cd pathfinder/hosts/deathstar
$EDITOR host.env              # set HOST_IP (required); check HOST_FQDN and the VM size
sudo ./install.sh --dry-run   # show what would change
sudo ./install.sh
```

The last script is an end-to-end smoke test. To pick up later changes: `git pull`,
then re-run `sudo ./install.sh` (idempotent). `install.sh` runs as root, so keep the
checkout root-owned or review it before running.

## Scripts (run order)

| Script | Purpose |
|--------|---------|
| `10-preflight.sh` | Read-only checks: Ubuntu, x86_64, VT-x (`vmx`) visible, `HOST_IP` configured. |
| `20-disable-ipv6.sh` | Disables IPv6 (`/etc/sysctl.d/60-disable-ipv6.conf`), as on Maul and Vader: no v6 route, and AAAA-preferring lookups stall image pulls. |
| `30-docker.sh` | Docker Engine from Docker's apt repo (key checked against Docker's published fingerprint); removes conflicting distro packages (`docker.io`, `podman-docker`, ...). |
| `40-kata.sh` | Loads `kvm_intel`, `vhost_net`, `vhost_vsock` (persisted in `/etc/modules-load.d/kata.conf`); installs `kata-go-static-$KATA_VERSION` to `/opt/kata` (sha256-pinned); writes `/etc/kata-containers/configuration.toml` (QEMU defaults + `KATA_VCPUS`/`KATA_MEMORY_MB`); runs `kata-runtime check`. |
| `50-docker-api-firewall.sh` | nftables table `inet docker_api`: only `DOCKER_API_ALLOWED_SOURCES` (+ `HOST_IP`) may reach `:2376`. Loaded at boot by `docker-api-firewall.service`. |
| `55-container-egress-firewall.sh` | nftables table `inet container_fw` (`container-fw.service`): containers may not open connections to `CONTAINER_BLOCKED_DESTS` (default: all private ranges) except `CONTAINER_ALLOWED_DESTS` (the UDM resolver on :53). Covers bridge networks only, so never give a container host, macvlan or ipvlan networking here. `docker.service` requires it, so Docker stays down if the filter is not loaded. |
| `60-docker-tls.sh` | CA, server cert (`/etc/docker/tls/`) and PentAGI client cert (`/root/pentagi-docker-client/`). Reissues before expiry or when `HOST_IP`/`HOST_FQDN` change. |
| `70-docker-daemon.sh` | `/etc/docker/daemon.json` (Kata runtime + default, TLS, `live-restore`) and a `docker.service` drop-in adding `-H tcp://HOST_IP:2376` and `Requires=docker-api-firewall.service`. Restarts Docker on change. |
| `80-smoke-test.sh` | Default runtime is `kata`; a container sees a guest kernel and has an IPv4 address; the TLS API accepts the client cert and refuses a client without one. |
| `90-sshd.sh` | Installs `/etc/ssh/sshd_config` and `sshd_config.d/ssh-audit_hardening.conf` (same on all four hosts): key-only login, hardware-backed key types only (YubiKey FIDO2 or Secure Enclave). Checks the effective config with `sshd -T` (fails if another `sshd_config.d` drop-in, e.g. Ubuntu's `50-cloud-init.conf`, re-enables passwords or root login) and rolls back on any failure before reloading `ssh`. Keep a session open while running it. |

Why the Go runtime: Kata 4.x made the Rust runtime the default, but Kata's Docker guide
still uses the Go one (needs Kata >= 3.29.0 with Docker 26+, tested with QEMU only). It
stays maintained until at least Kata 5.0. To upgrade, change `KATA_VERSION` **and**
`KATA_SHA256` together and re-run; the old install is kept as `/opt/kata.old-<version>`.

## Hook up PentAGI on Vader

1. Run `install.sh`; the smoke test must pass.
2. The client bundle is in `/root/pentagi-docker-client/` (`ca.pem`, `cert.pem`, `key.pem`).
   That key is root-equivalent on this host.
3. Seal it for Vader. Sealing only needs the public cert committed in the repo, so do it
   here (install `kubeseal`) and the key never leaves the host:

   ```bash
   cd /root/pentagi-docker-client
   kubectl create secret generic pentagi-docker-tls -n pentagi \
     --from-file=ca.pem --from-file=cert.pem --from-file=key.pem --dry-run=client -o yaml \
     | kubeseal --cert <pathfinder checkout>/sealed-secrets/certs/vader.pem --scope strict --format yaml \
     > <pathfinder checkout>/sealed-secrets/clusters/maul/pentagi/pentagi-docker-tls.sealed.yaml
   ```

4. Finish the worker PR in pathfinder's `pentagi/` (its README TODO): mount that secret as
   `DOCKER_CERT_PATH`, set `DOCKER_HOST=tcp://<HOST_IP>:2376`, `DOCKER_TLS_VERIFY=1`,
   `DOCKER_PUBLIC_IP=<HOST_IP>`, add netpol egress to `<HOST_IP>:2376`, then `replicas: 1`.
   PentAGI's startup sandbox check launches a real worker, so it is the first end-to-end
   test from Vader.

Keep these PentAGI settings as they are, for this host:
- `DOCKER_INSIDE=false`. `true` hands workers the Docker API, and an API client can start
  a `--runtime runc --privileged` container: Kata contains what runs *inside* a worker,
  not whoever holds API access.
- `DOCKER_NETWORK` unset or a bridge network, never `host` (Kata has no host networking).

## Verify

```bash
docker info --format '{{.DefaultRuntime}}'                    # kata
docker run --rm busybox uname -r                              # differs from `uname -r`
sudo /opt/kata/bin/kata-runtime check
sudo nft list table inet docker_api                           # counter on the drop rule
systemctl status docker-api-firewall docker
sudo openssl x509 -noout -subject -ext subjectAltName -enddate -in /etc/docker/tls/server-cert.pem
sysctl net.ipv6.conf.all.disable_ipv6                         # = 1
```

From Vader (or any allowed source holding the bundle):
`docker --tlsverify --tlscacert ca.pem --tlscert cert.pem --tlskey key.pem -H tcp://<HOST_IP>:2376 info`.

## Notes

- Worker VM size: every worker boots with `KATA_VCPUS` / `KATA_MEMORY_MB` (PentAGI sets no
  limits). Size host RAM for the number of flows you run at once, plus page cache for
  images (the Kali image is several GB).
- Workers reach whatever this host can reach (LAN and internet, per UDM rules). Scope that
  on the UDM; it is the "UDM scope rules" item in pathfinder's `pentagi/README.md`.
- PentAGI publishes worker ports from `DOCKER_PORTS_BASE` (28000) on `DOCKER_PUBLIC_IP`.
  Docker-published ports bypass host INPUT rules (ufw included); filter them on the UDM.
- Never enable `nftables.service` here: the stock `/etc/nftables.conf` flushes the whole
  ruleset, Docker's included.
- Certs: CA valid 10 years; server/client `DOCKER_TLS_DAYS`. A reissued client cert means
  re-running step 3 above (the old one stays valid until it expires; there is no revocation).

## Rollback

```bash
# Back to plain Docker (runc, unix socket only):
sudo rm /etc/systemd/system/docker.service.d/10-deathstar.conf /etc/docker/daemon.json
sudo systemctl daemon-reload && sudo systemctl restart docker
sudo systemctl disable --now docker-api-firewall    # removes the nft table
# Kata itself: sudo rm -rf /opt/kata /etc/kata-containers /etc/modules-load.d/kata.conf
# TLS material: sudo rm -rf /etc/docker/tls /root/pentagi-docker-client
```

IPv6: `sudo rm /etc/sysctl.d/60-disable-ipv6.conf && sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0`.
