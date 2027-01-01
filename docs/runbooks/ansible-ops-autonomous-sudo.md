# Runbook: `ansible-ops` Vault-Backed Autonomous Sudo

## Architecture Overview

To allow controlled, autonomous Ansible execution across all 3 Pop!_OS nodes (`beelink-amd`, `beelink-intel`, `dell`) without introducing `NOPASSWD` sudo or storing static credentials in git, `homelab_base` implements a **Vault-backed, time-bounded, revocable `become` workflow**:

| Component | Location / Path | Purpose |
| --- | --- | --- |
| Dedicated Linux user | `ansible-ops` on all 3 nodes | Separated from human admin accounts (`benjamindaunoravicius`, `benjdaun`); member of `sudo` group |
| SSH authentication | `~/.ssh/ansible-ops_ed25519` (Command Center only) | Dedicated Ed25519 key; `/home/ansible-ops/.ssh/authorized_keys` enforces `from="192.168.0.11"` (`ansible_ops_ssh_from` in `ansible/inventory/group_vars/all.yml`) |
| Audited sudoers drop-in | `/etc/sudoers.d/90-ansible-ops` (`0440`) | Enforces password-authenticated `sudo` (**no `NOPASSWD`**) and `Defaults:ansible-ops log_output` for full `sudoreplay` audit trails |
| Vault KV v2 secret | `secret/ansible-ops/become` (`secret/data/ansible-ops/become`) | Lives **outside** `secret/homelab/*`; stores `username`, `password`, and `password_sha512` |
| Dedicated Vault ACL policy | `ansible-become-reader` | Read-only access solely to `secret/data/ansible-ops/become` and `secret/metadata/ansible-ops/become` |
| Scoped Vault token role | `auth/token/roles/ansible-ops` | Mints `orphan: true`, `renewable: false` sprint tokens restricted strictly to `ansible-become-reader` with `token_explicit_max_ttl: "8h"` |
| Local sprint token cache | `~/.config/homelab/ansible-ops-token` (`0600`) | Transient token minted by `enable`, revoked and deleted by `disable`, auto-expires after `--ttl` |
| Control CLI | `scripts/ansible-ops-ctl.sh` | Idempotent `bootstrap`, `enable`, `disable`, `status`, `rotate`, and `with-hash` |
| Playbook wrapper | `ansible/run-ansible-ops.sh` | Fails closed when disabled/expired; injects `ansible_become_password` via `0600` temp file wiped on `EXIT` trap |
| Dedicated inventory | `ansible/inventory/ansible-ops-hosts.ini` | Mirrors `prod-hosts.ini` using `ansible_user=ansible-ops` and `~/.ssh/ansible-ops_ed25519` |

## Threat Model & Kill-Switch Guarantees

1. **Zero `NOPASSWD` on any node:** Even if the `~/.ssh/ansible-ops_ed25519` key were compromised, SSH alone cannot escalate to `root` without the Vault-stored sudo password.
2. **Real Vault kill switch (zero SSH required):**
   - Running `./scripts/ansible-ops-ctl.sh disable` revokes the active sprint token in Vault (both via `auth/token/revoke-self` and `auth/token/revoke-accessor` for all tracked accessors) and wipes `~/.config/homelab/ansible-ops-token`.
   - Even if a sprint token was copied elsewhere prior to `disable`, Vault immediately returns **HTTP 403** on any read of `secret/data/ansible-ops/become`.
   - Even if `disable` is forgotten, sprint tokens are **orphan, non-renewable, and bounded by `--ttl`** (default `2h`, hard cap `8h`), so autonomous `become` automatically reverts to fail-closed.
3. **Policy separation from `homelab-operator`:**
   - `homelab-operator` has write-only (`create`, `update`) on `secret/data/ansible-ops/become` and metadata read-only on `secret/metadata/ansible-ops/become` — direct reads of `secret/data/ansible-ops/become` return **HTTP 403**.
   - `external-secrets` (`ClusterSecretStore/vault-backend`) is scoped strictly to `secret/data/homelab/*` and has zero access to `secret/ansible-ops/*`.
4. **Network source restriction:** `/home/ansible-ops/.ssh/authorized_keys` enforces `from="192.168.0.11"`, rejecting SSH connections from any host other than the Command Center Mac.
5. **No secrets in git, process args, or logs:**
   - `ANSIBLE_OPS_PASSWORD_HASH` is asserted non-empty at runtime with `no_log: true`.
   - `ansible/run-ansible-ops.sh` passes `ansible_become_password` via `-e @<tmpfile>` (`0600`, inside a `0700` `mktemp -d` directory truncated and deleted on `EXIT`/`INT`/`TERM`), never via CLI flags visible in `ps`.
6. **Full `sudoreplay` audit trail:** Every privileged command run by `ansible-ops` records session output on each target node under `/var/log/sudo-io`.

## One-Time Initial Bootstrap (`-K`)

Before `ansible-ops` can connect to the 3 nodes, provision the local key + Vault objects, then run the **one-time interactive `-K` Ansible bootstrap** using your personal admin accounts (`prod-hosts.ini`):

### Step 1: Bootstrap local SSH key & Vault secret (already idempotent)

```bash
./scripts/ansible-ops-ctl.sh bootstrap
```

This generates `~/.ssh/ansible-ops_ed25519` (if missing), configures Vault policy `ansible-become-reader` + token role `ansible-ops`, creates `secret/ansible-ops/become`, and verifies `homelab-operator` gets HTTP 403 on direct read.

### Step 2: One-time `-K` node provisioning (dry-run diff, then apply)

Enable a short 15-minute window so `with-hash` can inject `ANSIBLE_OPS_PASSWORD_HASH` transiently into `ansible-playbook` without printing any secret to your terminal:

```bash
./scripts/ansible-ops-ctl.sh enable --ttl 15m

# Mandatory dry-run diff first (prompts once for your personal sudo password via -K):
./scripts/ansible-ops-ctl.sh with-hash -- \
  ansible-playbook -i ansible/inventory/prod-hosts.ini ansible/base.yml --tags ansible-ops -K --check --diff

# Apply after reviewing the diff:
./scripts/ansible-ops-ctl.sh with-hash -- \
  ansible-playbook -i ansible/inventory/prod-hosts.ini ansible/base.yml --tags ansible-ops -K
```

### Step 3: Verify autonomous `ansible-ops` dry-run & lock the kill switch

```bash
# Verify ansible-ops can SSH + sudo autonomously across all 3 nodes (read-only --check):
./ansible/run-ansible-ops.sh ansible/base.yml --tags ansible-ops --check --diff

# Immediately revoke sprint token when done:
./scripts/ansible-ops-ctl.sh disable
./scripts/ansible-ops-ctl.sh status
```

## Day-to-Day Sprint & Kill-Switch Usage

```bash
# 1. Enable a bounded autonomous sprint window (default: 2h, max: 8h)
./scripts/ansible-ops-ctl.sh enable --ttl 2h

# 2. Check active status & remaining TTL
./scripts/ansible-ops-ctl.sh status

# 3. Mandatory --check --diff before any apply
./ansible/run-ansible-ops.sh ansible/base.yml --check --diff

# 4. Apply after reviewing the diff
./ansible/run-ansible-ops.sh ansible/base.yml

# 5. Disable immediately after the sprint (instant Vault revocation, zero SSH calls)
./scripts/ansible-ops-ctl.sh disable
```

Emergency out-of-band kill switch via Vault UI: log into `https://vault.lab.beavertech.xyz` via Pocket ID OIDC (`admins` group) and revoke the token accessor (shown by `status`) or set `ansible-become-reader` policy to `deny`.

## Inspecting `sudoreplay` Audit Logs

Because `/etc/sudoers.d/90-ansible-ops` enables `Defaults:ansible-ops log_output`, every privileged command executed by `ansible-ops` is recorded under `/var/log/sudo-io` on each node.

On any node (`beelink-amd`, `beelink-intel`, or `dell`):

```bash
# List all recorded sudo sessions for ansible-ops
sudo sudoreplay -l user ansible-ops

# Filter sessions from a specific time range
sudo sudoreplay -l user ansible-ops fromdate "2027-01-01"

# Replay a specific session by TSID (from the TSID= column in -l output)
sudo sudoreplay <TSID>
```

## Password Rotation

Rotate the `ansible-ops` sudo password on demand (e.g. quarterly or after any incident):

```bash
./scripts/ansible-ops-ctl.sh enable --ttl 15m
./scripts/ansible-ops-ctl.sh rotate
./ansible/run-ansible-ops.sh ansible/base.yml --tags ansible-ops --check
./scripts/ansible-ops-ctl.sh disable
```

**Why `rotate` never desyncs Vault from the nodes:**
1. `rotate` generates the new password and SHA-512 hash in a `0600` temp directory (wiped on `EXIT`).
2. It runs `./ansible/run-ansible-ops.sh ansible/base.yml --tags ansible-ops` with `ANSIBLE_OPS_PASSWORD_HASH=<new_hash>` — authenticating `sudo` with the **current** Vault password while writing the **new** hash to `/etc/shadow` on all 3 nodes.
3. **Only if all 3 nodes exit 0** does `rotate` commit the new `{username, password, password_sha512}` to Vault `secret/data/ansible-ops/become`.

**Recovery if a node was offline during rotation:** Re-run the one-time `-K` command against the missed node (`--limit <ip>`) using `./scripts/ansible-ops-ctl.sh with-hash -- ansible-playbook -i ansible/inventory/prod-hosts.ini ansible/base.yml --tags ansible-ops --limit <ip> -K` to re-sync `/etc/shadow` from the current Vault version.
