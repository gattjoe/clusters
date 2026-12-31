# Vader host config

Host setup for Vader (K3s worker). Run on the host as root.

```bash
git clone <repo-url> pathfinder && cd pathfinder/hosts/vader
sudo ./install.sh --dry-run   # show what would change
sudo ./install.sh
```

Re-run after `git pull` to pick up changes (idempotent). `install.sh` runs as root, so keep the checkout root-owned or review it first.

## Scripts (run order)

| Script | Purpose |
|--------|---------|
| `20-disable-ipv6.sh` | Disables IPv6 (`/etc/sysctl.d/60-disable-ipv6.conf`, applied immediately). Avoids stalls on AAAA-preferring lookups of dual-stack CDNs (e.g. cdn01.quay.io), which made image pulls time out on Maul. |
| `25-dns-resolver.sh` | Points `/etc/resolv.conf` at the DHCP nameserver (the UDM) if it currently uses a local stub (`127.0.0.53`); otherwise does nothing. Same script on all three cluster hosts; see "Host DNS" in `hosts/README.md`. |
| `30-k3s-config.sh` | Stages the join config: kubelet sysctls (`90-kubelet.conf`, required by `protect-kernel-defaults`), the audit policy and `/var/log/k3s`, and `/etc/rancher/k3s/config.yaml`. Does not install k3s or create the token. |
| `90-sshd.sh` | Installs `/etc/ssh/sshd_config` and `sshd_config.d/ssh-audit_hardening.conf` (same on all four hosts): key-only login, hardware-backed key types only (YubiKey FIDO2 or Secure Enclave). Checks the effective config with `sshd -T` (fails if another `sshd_config.d` drop-in, e.g. Ubuntu's `50-cloud-init.conf`, re-enables passwords or root login) and rolls back on any failure before reloading `ssh`. Keep a session open while running it. |

## Join (Vader becomes a second embedded-etcd server)

Prerequisites: maul is on etcd (v1.37.4+k3s1), the pg-backup dumps exist, and vader's sealed-secrets key is copied into maul's controller.

```bash
# on maul: snapshot first, then read the join token
sudo k3s etcd-snapshot save --name pre-vader-join
sudo cat /var/lib/rancher/k3s/server/token

# on vader: uninstall FIRST. It deletes /etc/rancher/k3s and /var/lib/rancher/k3s, so anything
# staged earlier is lost, and k3s would then start as its own single-node cluster instead of joining.
sudo /usr/local/bin/k3s-uninstall.sh           # drops the old standalone state; /mnt data is untouched
sudo ./install.sh                              # stages config, sysctls, audit policy (fails loudly if a file did not land)
sudo install -m 0600 /dev/stdin /etc/rancher/k3s/join-token   # paste the token, Ctrl-D
sudo test -s /etc/rancher/k3s/config.yaml && sudo test -s /var/lib/rancher/k3s/server/audit.yaml && echo staged
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION='v1.37.4+k3s1' INSTALL_K3S_EXEC=server sh -
```

Before the uninstall, confirm on maul that `k3s server --help | grep token-file` lists the flag, and that `diff /etc/rancher/k3s/config.yaml hosts/maul/files/etc/rancher/k3s/config.yaml` is empty (the join config assumes maul's committed copy is its live one). Vader is down between the uninstall and the join completing, so do it in one sitting.

The version must equal maul's. `config.yaml` carries every flag; nothing extra goes on the command line. The standalone state in `/var/lib/rancher` is discarded, so every vader workload is recreated from git by ArgoCD. CNPG will not adopt the existing data in `/mnt/postgres` and `/mnt/pentagi-pg` by itself (initdb into a non-empty dir fails): plan that before running the uninstall.

## Verify

```bash
sysctl net.ipv6.conf.all.disable_ipv6                     # = 1
curl -sI --max-time 10 https://cdn01.quay.io/ | head -3   # connects (getent still lists AAAA records; that's DNS, not the kernel)
```

### Cutover order around the join (databases and apps)

The "vader apps in-cluster" PR (do not merge it before vader has joined) moves every vader app to `https://kubernetes.default.svc`, pins them to node `vader`, and moves `sealed-secrets/clusters/vader/*` into `clusters/maul/`. Around it:

1. Before the reset: scale down writers, hibernate `mitmproxy-db` and `pentagi-db` (`cnpg.io/hibernation=on`), take a final dump of each.
2. Before the reset: remove the finalizers from the generated `cert-manager-vader`, `coredns-custom-vader`, `sealed-secrets-vader`, `sealed-secrets-store-vader` Applications and delete the `vader` cluster Secret in `argocd`, so removing them cannot delete resources on the rebuilt vader.
3. Reset k3s on vader and join (above). Wait for `kubectl get nodes` to show vader Ready.
4. Create namespaces `mitm-proxy` and `pentagi`; apply `sealed-secrets/clusters/maul/pentagi/pentagi-db-app.sealed.yaml` by hand so the Secret exists before any Cluster; recreate the two CNPG PVCs (`mitmproxy-db-1`, `pentagi-db-1`) with labels `cnpg.io/cluster`, `cnpg.io/instanceName`, `cnpg.io/instanceRole=primary`, `cnpg.io/pvcRole=PG_DATA` and annotations `cnpg.io/nodeSerial="1"`, `cnpg.io/pvcStatus=ready`, bound by `volumeName` to `postgres-local-pv` / `pentagi-pg-pv`.
5. Merge the PR. Verify both Clusters report healthy without an `initdb` job, row counts match the dumps, the loader inserts and blocky writes DNS logs.

Join check (from anywhere with a maul context): `kubectl get nodes` shows maul and vader Ready with roles `control-plane,etcd,master`, and `kubectl -n kube-system get endpoints kube-controller-manager` is unchanged. After the join, `kubectl get --raw /livez?verbose` still reports `etcd ok`.

## Rollback

```bash
sudo rm /etc/sysctl.d/60-disable-ipv6.conf
sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0
```

## Taint

Vader carries `node-role.kubernetes.io/control-plane:NoSchedule` so workloads from other nodes never land on the database node. Every vader-pinned workload in the repo has the matching toleration (next to its `nodeSelector`/affinity); new ones must too, or they stay Pending. `node-taint` in `config.yaml` makes it survive a rebuild; on the running node apply it once, after the PR that adds the tolerations has synced:

```bash
kubectl taint node vader node-role.kubernetes.io/control-plane:NoSchedule
```
