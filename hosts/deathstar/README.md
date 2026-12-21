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
| `55-container-egress-firewall.sh` | nftables table `inet container_fw` (`container-fw.service`): containers may not open connections to `CONTAINER_BLOCKED_DESTS` (default: all private ranges) except `CONTAINER_ALLOWED_DESTS` (the UDM resolver on :53, plus lab targets you add). With `ARTEX_ENABLED=1` it also limits the ARTEX panel port `:8787` to `ARTEX_PANEL_ALLOWED_SOURCES`. Applies to PentAGI workers too. |
| `60-docker-tls.sh` | CA, server cert (`/etc/docker/tls/`) and PentAGI client cert (`/root/pentagi-docker-client/`). Reissues before expiry or when `HOST_IP`/`HOST_FQDN` change. |
| `70-docker-daemon.sh` | `/etc/docker/daemon.json` (Kata runtime + default, TLS, `live-restore`) and a `docker.service` drop-in adding `-H tcp://HOST_IP:2376` and `Requires=docker-api-firewall.service`. Restarts Docker on change. |
| `80-smoke-test.sh` | Default runtime is `kata`; a container sees a guest kernel and has an IPv4 address; the TLS API accepts the client cert and refuses a client without one. |
| `90-sshd.sh` | Installs `/etc/ssh/sshd_config` and `sshd_config.d/ssh-audit_hardening.conf` (same on all four hosts): key-only login, hardware-backed key types only (YubiKey FIDO2 or Secure Enclave). Checks the effective config with `sshd -T` (fails if another `sshd_config.d` drop-in, e.g. Ubuntu's `50-cloud-init.conf`, re-enables passwords or root login) and rolls back on any failure before reloading `ssh`. Keep a session open while running it. |
| `95-artex.sh` | Only with `ARTEX_ENABLED=1`: ARTEX under `ARTEX_DIR`, from the release Compose file (sha256-pinned) plus `artex/docker-compose.override.yml` (images by digest). Writes `.env` (0600) once with new DB password and runner token. See [ARTEX](#artex). |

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

## ARTEX

[ARTEX](https://github.com/baarai/artex) (AI-driven pentest platform) runs here as a second
tenant next to PentAGI's workers, from its published images. It was reviewed before adoption
(vendor-mode security review, verdict "adopt with conditions"); the conditions are what this
setup implements:

- **Kata everywhere but one container.** Postgres, the panel and every per-task worker and egress
  proxy run in Kata VMs (the daemon default). `artex-runner` runs on runc because it holds
  `/var/run/docker.sock`, which cannot be shared into a VM: it is root-equivalent on this host.
  If the panel's "agent isolation self-test" fails under Kata, set `ARTEX_PANEL_RUNTIME=runc`.
- **Panel reachable only through the cluster.** It listens on `HOST_IP:8787`, and
  `55-container-egress-firewall.sh` drops every source but vader's node IP. Users go to
  `https://artex.echobase.network` (`artex-ingress/` in pathfinder: Traefik, maul-sso, TLS, then
  an nginx proxy pinned to vader whose NetworkPolicy lets it reach only this host's :8787), then
  ARTEX's own login. Traefik and nginx both strip the SSO cookie and identity headers. The hop
  from vader to here is plain HTTP across VLANs, so ARTEX's own password and bearer tokens
  cross it in cleartext: anything that can sniff or ARP-spoof either VLAN can capture an admin
  session. Accepted until TLS (mutual, from the proxy) is added on this hop; see review F-2/F-9.
- **Workers cannot reach the LAN.** The container egress firewall blocks every private range
  except `CONTAINER_ALLOWED_DESTS`. Each lab target gets its own deathstar-only port in the
  cluster: DVWA is `http://192.168.3.5:8080` (`dvwa-lab` LoadBalancer, source range and
  NetworkPolicy limited to this host). Never allow a Traefik address on :443: that opens every
  ingress on the IP to every worker here, PentAGI's included, which have no scope limit.
- **Pinned.** Release `ARTEX_VERSION` (`v0.7.2`): its commit, the Compose file's sha256 and four
  image digests, all in `host.env`. The review covered `main` at `f738066`, 181 commits later
  than v0.7.2, which lacks that commit's per-command Landlock policy; Kata and the firewall are
  the containment here. ARTEX builds against a fork of its agent SDK
  (`github.com/BaaRai/Norma` v0.4.14, same maintainer); review both diffs on every upgrade.

### Install

1. UDM egress for this host (domains): `ghcr.io`, `pkg-containers.githubusercontent.com`,
   `raw.githubusercontent.com`, and your LLM endpoint (`api.anthropic.com` for a dedicated,
   spend-limited key). A LAN model works too, but the panel is a container, so its
   `host:port` must also go in `CONTAINER_ALLOWED_DESTS` (and `ARTEX_LLM_BASE_URL` in `.env`).
2. UniFi: reserve this host's address (`192.168.7.31`; it is hard-coded in pathfinder's `artex-ingress/` and
   `dvwa/base/dvwa.yaml`, change them together) and allow inter-VLAN TCP vader `192.168.3.5` ->
   `192.168.7.31:8787` (proxy to panel) and `192.168.7.31` -> `192.168.3.5:8080` (workers to
   DVWA). DNS: `artex.echobase.network` -> a Traefik LoadBalancer address (pathfinder's root `CLAUDE.md`).
3. Set `ARTEX_ENABLED=1` in `host.env`, then `sudo ./install.sh` (re-runs 55 with the panel rule).
4. Add the LLM key to `/opt/artex/.env` by hand, e.g. `ANTHROPIC_API_KEY=...` (never in this
   repo), and `sudo bash scripts/95-artex.sh` again to restart with it.
5. First login: create the admin account in the console straight away (SSO is in front, but ARTEX
   has one flat admin role). Keep the approval gates on; leave web search on its default
   backend; do not enable the shared browser, ScopeSentry MCP or the gsc-sast skill.

### Smoke test (this runtime combination is not one the vendor tests)

Run one task against a lab target listed in `CONTAINER_ALLOWED_DESTS` and check:
- the task starts and its worker resolves names (Docker's embedded DNS inside a Kata VM);
- `docker inspect --format '{{.HostConfig.Runtime}}' $(docker ps -q)`: `kata` for all but `artex-runner`;
- an out-of-scope private address fails from the worker, and `nft list table inet container_fw`
  shows the drop counter rising.

### Upgrade

Pick the new release, then update `ARTEX_VERSION`, `ARTEX_COMMIT`, `ARTEX_COMPOSE_SHA256` and the
four `*_DIGEST` values together, after reviewing the ARTEX and Norma diffs since the pinned ones.
Digest of an image tag (no Docker needed):
`T=$(curl -s "https://ghcr.io/token?scope=repository:baarai/artex:pull" | jq -r .token); curl -sI -H "Authorization: Bearer $T" -H 'Accept: application/vnd.oci.image.index.v1+json' https://ghcr.io/v2/baarai/artex/manifests/<tag> | grep -i docker-content-digest`
(repeat for `artex-runner`, `artex-worker`, `artex-egress-proxy`).

Remove: `cd /opt/artex && docker compose -f docker-compose.ghcr.yml -f docker-compose.override.yml down -v`,
then set `ARTEX_ENABLED=0` and re-run `55-container-egress-firewall.sh`.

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
