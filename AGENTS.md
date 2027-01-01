# Homelab Base — Agent Instructions

## Single Source of Truth (Zero Unmanaged Drift)

Codify every persistent change in this repo before applying it:
- **Node inventory & addressing:** `ansible/inventory/prod-hosts.ini` is the authoritative record of hosts, Wi-Fi IPs, `wifi_mac` (for Fizz router DHCP reservations at `192.168.0.1`), wired switch IPs (`10.10.0.0/24`), SSH users, and per-node key paths.
- **OS & networking:** `ansible/base.yml` (`ansible/roles/node-base/`) manages `sshd` hardening, the `homelab-switch` wired NetworkManager profile, `/etc/hosts` `.switch` mesh entries, dynamic TTM GTT tuning (`beelink-amd`), and the dedicated `ansible-ops` autonomous sudo user.
- **Kubernetes & platform:** `ansible/playbook.yml` (`k3s-server`, `k3s-agent`) and `terraform/` live here; live Argo CD cluster applications are managed by `git@github.com:benjdaun/homelab-gitops.git` (`applications/`, watched by root app `homelab`).
- **Architecture docs:** `docs/architecture/` (LikeC4, served at `https://docs.lab.beavertech.xyz/` via Garage S3) is the living architecture view of the platform. After any significant change (nodes, networks/VIPs, storage, platform services, SSO/PKI, or workloads), run the `update-homelab-docs` skill to update, validate, lint, and publish the diagrams.
- **Drift check (mandatory `--check --diff` before apply):** Always run a dry-run diff before applying any Ansible change — either autonomously during an enabled sprint window (`./ansible/run-ansible-ops.sh ansible/base.yml --check --diff`) or interactively via legacy `-K` (`ansible-playbook -i ansible/inventory/prod-hosts.ini ansible/base.yml --skip-tags ansible-ops -K --check --diff`, or wrapped in `./scripts/ansible-ops-ctl.sh with-hash --` to include `ansible-ops`).
- **Ad-hoc SSH:** Use SSH for read-only inspection and diagnostics; move any persistent fix into Ansible or GitOps manifests before finishing.

## Git Workflow (Branches, Worktrees & PRs)

- Develop every change on a dedicated feature branch (using `git worktree` under `../.worktrees/` for parallel tasks or isolated subagent work) rather than committing directly to `main`.
- Open a Pull Request into `main` for review and merge, then remove the merged branch and worktree.

## Command Center & SSH Conventions

- This Mac is the command center. Each node has a dedicated Ed25519 key (`~/.ssh/<node>_ed25519`) configured with `IdentitiesOnly yes` in `~/.ssh/config`.
- All nodes enforce key-only SSH via `/etc/ssh/sshd_config.d/99-hardening.conf` (`PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`). Always validate with `sshd -t` before reloading SSH, and verify new key access before removing an old key.
- Keep private keys, tokens, and passwords out of git.

## Network & Hardware Invariants

- **Dual-network split:** Wi-Fi (`192.168.0.0/24`, DHCP-reserved on `192.168.0.1`, DHCP pool `.10–.200`) carries the default route and internet access. The unmanaged ethernet switch (`10.10.0.0/24`, `homelab-switch` profile) carries inter-node and K3s Flannel/Longhorn replication traffic and MUST keep `ipv4.never-default yes` so it never hijacks the default route.
- **Node quirks:** All three nodes run Pop!_OS 24.04 LTS and enforce password-authenticated `sudo` (zero `NOPASSWD`). Personal admin accounts require interactive `-K`; autonomous Ansible runs use the dedicated `ansible-ops` account with Vault-backed revocable `become` and full `sudoreplay` output logging (`Defaults:ansible-ops log_output`). `beelink-amd` has an AMD Ryzen 7 5800H / Radeon Vega 8 (`gfx90c`, 16 GiB UMA) and no Linux PWM fan control (BIOS-managed fan curve).

## Cluster Platform, Secrets & SSO

- **3-Node HA K3s:** All three nodes run embedded etcd `control-plane,etcd` (`v1.37.4+k3s1`). Keepalived unicast VRRP serves the K3s API VIP at `192.168.0.239:6443` (`~/.kube/config`), and MetalLB L2 serves `192.168.0.240–250` with Traefik pinned to `192.168.0.240` (`*.lab.beavertech.xyz`).
- **Vault autonomous operation (no root token needed):** Exchange a short-lived Kubernetes token from `ServiceAccount/vault-operator` (`vault` namespace) at `https://vault.lab.beavertech.xyz/v1/auth/kubernetes/login` with `role: "homelab-operator"` to manage `secret/homelab/*`, `auth/oidc/*`, and ACL policies. Never print or commit secrets.
- **Autonomous Ansible `become` (`ansible-ops` + Vault Kill Switch):** Host-level Ansible runs can execute without interactive `-K` during an explicitly enabled, time-bounded sprint window (see `docs/runbooks/ansible-ops-autonomous-sudo.md`):
  - **Secret isolation:** The `ansible-ops` sudo password and SHA-512 hash live at Vault KV v2 `secret/ansible-ops/become` (outside `secret/homelab/*`), readable only by dedicated policy `ansible-become-reader`. `homelab-operator` is write-only on `secret/data/ansible-ops/become` (HTTP 403 on read).
  - **Kill switch (`scripts/ansible-ops-ctl.sh`):**
    - `./scripts/ansible-ops-ctl.sh enable --ttl 2h` mints an orphan, non-renewable Vault sprint token (max TTL `8h`) cached at `~/.config/homelab/ansible-ops-token` (`0600`).
    - `./scripts/ansible-ops-ctl.sh status` reports `ENABLED`/`DISABLED` and remaining TTL.
    - `./scripts/ansible-ops-ctl.sh disable` immediately revokes active sprint token(s) in Vault and deletes the local token file (zero SSH calls).
    - `./scripts/ansible-ops-ctl.sh rotate` generates a new password + SHA-512 hash, updates all 3 nodes first, then commits the new secret to Vault.
  - **Execution (`ansible/run-ansible-ops.sh`):** Always run `--check --diff` before applying (`./ansible/run-ansible-ops.sh ansible/base.yml --check --diff` -> review -> `./ansible/run-ansible-ops.sh ansible/base.yml`). Fails closed when disabled or expired; injects `ansible_become_password` via a `0600` temp file wiped on `EXIT` trap (never printed/logged). Disable immediately when the sprint finishes.
- **SSO (Pocket ID v3 + `oauth2-proxy`):** Pocket ID (`https://id.lab.beavertech.xyz`, backed by HA Crunchy Postgres) is the OIDC IdP (`admins` group). Argo CD (local `admin` disabled) and Vault use native OIDC; unauthenticated UIs (e.g. Longhorn at `https://longhorn.lab.beavertech.xyz`) opt into SSO via Traefik annotation `traefik.ingress.kubernetes.io/router.middlewares: oauth2-proxy-auth-chain@kubernetescrd`.
