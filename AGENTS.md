# Homelab Base — Agent Instructions

## Single Source of Truth (Zero Unmanaged Drift)

Codify every persistent change in this repo before applying it:
- **Node inventory & addressing:** `ansible/inventory/prod-hosts.ini` is the authoritative record of hosts, Wi-Fi IPs, `wifi_mac` (for Fizz router DHCP reservations at `192.168.0.1`), wired switch IPs (`10.10.0.0/24`), SSH users, and per-node key paths.
- **OS & networking:** `ansible/base.yml` (`ansible/roles/node-base/`) manages `sshd` hardening, the `homelab-switch` wired NetworkManager profile, and `/etc/hosts` `.switch` mesh entries.
- **Kubernetes & platform:** `ansible/playbook.yml` (`k3s-server`, `k3s-agent`) and `terraform/` live here; live Argo CD cluster applications are managed by `git@github.com:benjdaun/homelab-gitops.git` (`applications/`, watched by root app `homelab`).
- **Architecture docs:** `docs/architecture/` (LikeC4, served at `https://docs.lab.beavertech.xyz/`) is the living architecture view of the platform. Whenever a significant change lands (new/removed nodes, network/VIP changes, new platform services, SSO/PKI changes, or new workloads), update the relevant `.c4` files, verify with `npm run validate`, and republish so docs stay in sync with the cluster.
- **Drift check:** Run `ansible-playbook -i ansible/inventory/prod-hosts.ini ansible/base.yml -K --check --diff` to verify nodes match code.
- **Ad-hoc SSH:** Use SSH for read-only inspection and diagnostics; move any persistent fix into Ansible or GitOps manifests before finishing.

## Command Center & SSH Conventions

- This Mac is the command center. Each node has a dedicated Ed25519 key (`~/.ssh/<node>_ed25519`) configured with `IdentitiesOnly yes` in `~/.ssh/config`.
- All nodes enforce key-only SSH via `/etc/ssh/sshd_config.d/99-hardening.conf` (`PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`). Always validate with `sshd -t` before reloading SSH, and verify new key access before removing an old key.
- Keep private keys, tokens, and passwords out of git.

## Network & Hardware Invariants

- **Dual-network split:** Wi-Fi (`192.168.0.0/24`, DHCP-reserved on `192.168.0.1`, DHCP pool `.10–.200`) carries the default route and internet access. The unmanaged ethernet switch (`10.10.0.0/24`, `homelab-switch` profile) carries inter-node and K3s Flannel/Longhorn replication traffic and MUST keep `ipv4.never-default yes` so it never hijacks the default route.
- **Node quirks:** All three nodes run Pop!_OS 24.04 LTS and require an interactive `sudo` password (`-K` in Ansible). `beelink-amd` has an AMD Ryzen 7 5800H / Radeon Vega 8 (`gfx90c`, 16 GiB UMA) and no Linux PWM fan control (BIOS-managed fan curve).

## Cluster Platform, Secrets & SSO

- **3-Node HA K3s:** All three nodes run embedded etcd `control-plane,etcd` (`v1.37.4+k3s1`). Keepalived unicast VRRP serves the K3s API VIP at `192.168.0.239:6443` (`~/.kube/config`), and MetalLB L2 serves `192.168.0.240–250` with Traefik pinned to `192.168.0.240` (`*.lab.beavertech.xyz`).
- **Vault autonomous operation (no root token needed):** Exchange a short-lived Kubernetes token from `ServiceAccount/vault-operator` (`vault` namespace) at `https://vault.lab.beavertech.xyz/v1/auth/kubernetes/login` with `role: "homelab-operator"` to manage `secret/homelab/*`, `auth/oidc/*`, and ACL policies. Never print or commit secrets.
- **SSO (Pocket ID v3 + `oauth2-proxy`):** Pocket ID (`https://id.lab.beavertech.xyz`, backed by HA Crunchy Postgres) is the OIDC IdP (`admins` group). Argo CD (local `admin` disabled) and Vault use native OIDC; unauthenticated UIs (e.g. Longhorn at `https://longhorn.lab.beavertech.xyz`) opt into SSO via Traefik annotation `traefik.ingress.kubernetes.io/router.middlewares: oauth2-proxy-auth-chain@kubernetescrd`.
