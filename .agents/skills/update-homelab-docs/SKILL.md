---
name: update-homelab-docs
description: >-
  Update, validate, lint, and publish the homelab LikeC4 architecture portal
  (https://docs.lab.beavertech.xyz/). Use after landing infrastructure, network,
  storage, platform service, ingress/SSO, PKI, or workload changes in homelab_base
  or homelab-gitops, or when asked to sync or publish homelab architecture docs.
---

# Update Homelab Architecture Docs

Keep the LikeC4 architecture model in `/Users/benjdaun/workspace/homelab_base/docs/architecture/` synchronized with the live homelab platform and published to Garage S3 (`s3://docs/` → `https://docs.lab.beavertech.xyz/`).

Use Node 24 for all LikeC4 commands:
```bash
export PATH="/Users/benjdaun/.nvm/versions/node/v24.15.0/bin:$PATH"
```

## 1. Assess Session Changes

Gather every change landed in this session before touching `.c4` files:
- Check `git status`, `git diff`, and recent session commits (`git log`) across both `/Users/benjdaun/workspace/homelab_base` and `/Users/benjdaun/workspace/homelab-gitops`.
- When runtime state changed (new node, IP, bucket, ingress, or Argo CD app), verify exact names, namespaces, URLs, and ports against live manifests or `kubectl`.
- Separate **architecture-significant** changes (nodes, networks/VIPs/CIDRs, Argo CD apps, ingress/SSO routes, storage tiers, Vault/PKI flows, workloads) from minor tuning/typos that need no diagram change.

**Done when:** Every architecture-significant change from the session is enumerated with verified names, addresses, and relationships — or, if none exist, stop and report that no diagram update is needed.

## 2. Place Changes in the Modular Structure

Inspect `docs/architecture/` and map each change from Step 1 to its owning file:

| Change Type | Target File | Convention |
| --- | --- | --- |
| Core platform service (GitOps, Edge/Ingress, Identity/SSO, Secrets/PKI, Storage, Telemetry) | `model/platform-<domain>.c4` | Extend `homelab` (`extend homelab { ... }`); create a new `model/platform-<domain>.c4` only for a genuinely new platform domain. |
| Operator, workstation, external service, or cluster core | `model/landscape.c4` | Top-level elements and `clusterCore`. |
| Application or PoC workload | `workloads/<name>.c4` | Co-locate `extend homelab { ... }` elements, workload edges, subsystem view, and dynamic sequence flow in one file. |
| Physical node, NIC/VLAN, VIP, or pod placement (`instanceOf`) | `deployment/physical-network.c4` | Reflect real node placement and dual-network split (`192.168.0.0/24` vs `10.10.0.0/24`). |
| Landscape (`index`), Platform L2 (`platform-containers`), or shared views | `views/overview.c4`, `views/physical.c4`, `views/ingress-sso.c4` | Wire `navigateTo` drill-downs and explicit titles for any rolled-up multi-edge links. |
| New semantic kind, tag, color, or relationship kind | `spec.c4` | Only edit when existing kinds do not fit. |

**Single-owner edge rule:** Define cross-cutting relationships in the subsystem or workload file that owns the integration so edges are never duplicated across files.

**Done when:** Every enumerated change is mapped to exact target `.c4` files and affected views.

## 3. Update, Validate, and Lint

Apply the mapped edits, then run the full validation and lint pass from `/Users/benjdaun/workspace/homelab_base/docs/architecture`:

```bash
export PATH="/Users/benjdaun/.nvm/versions/node/v24.15.0/bin:$PATH"
npm run validate
npm run export:all
python3 /Users/benjdaun/workspace/homelab_base/.agents/skills/update-homelab-docs/scripts/lint-model.py
```

Fix every issue reported before moving to Step 4:
- **`npm run validate` (`--max-warnings 0`):** Fixes syntax, broken `[[fqn]]` Markdown cross-links, invalid `tech:`/`bootstrap:` icons, and layout errors.
- **`lint-model.py`:**
  - Fails on any rolled-up `[...]` edge label in `exports/model.json` — fix by adding an explicit `include A -> B with { title '...' }` override in the affected view.
  - Fails on broken `navigateTo` targets or duplicate view IDs.
  - Reports an informational inventory cross-check against `ansible/inventory/prod-hosts.ini` and `homelab-gitops/applications/*.yaml` so newly added hosts or Argo CD apps are caught.
- **LikeC4 rule-ordering gotcha:** Keep `exclude` rules after `include ... with { navigateTo ... }` rules, because `include X with { ... }` re-includes edges attached to `X`.

**Done when:** `npm run validate`, `npm run export:all`, and `lint-model.py` all exit `0` with zero errors and zero warnings.

## 4. Publish and Commit

Publish the updated portal directly to Garage S3 (`s3://docs/` → `https://docs.lab.beavertech.xyz/`):

```bash
export PATH="/Users/benjdaun/.nvm/versions/node/v24.15.0/bin:$PATH"
cd /Users/benjdaun/workspace/homelab_base/docs/architecture
npm run publish
```

`publish.sh` autonomously retrieves `secret/homelab/garage-docs` from Vault via `ServiceAccount/vault-operator` (or uses `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` if set) and runs a 3-pass atomic `aws s3 sync` to `https://s3.lab.beavertech.xyz` with zero `homelab-gitops` commits or pod restarts.

Verify and wrap up:
- Confirm `npm run publish` exits `0` and check `kubectl -n garage exec garage-0 -- /garage bucket info docs` if needed.
- Commit only the updated files under `docs/architecture/` in `homelab_base` (leave unrelated untracked files untouched), and push if pushing session changes.

**Done when:** The updated portal is live in Garage `s3://docs/`, validation/linting passed cleanly, and `docs/architecture/` changes are committed.
