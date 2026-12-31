# Pillar 5 Design — Agentic Operations, Admission Guardrails & Sub-Agent Execution Waves

**Status:** **CONFIRMED (1/1 Decision Locked — All 11/11 Platform Decisions Complete)**  
**Goal:** Make the homelab safely and autonomously operable by AI agents, enforce zero-overhead cluster safety guardrails, clean up existing Argo CD drift, and execute implementation cleanly across **Neon / Helium** sub-agents (or `/swarm`) in two stabilized delivery phases with strict orchestrator verification before every PR merge.

---

## 1. Confirmed Architectural Decision (`D-OPS-1`: Option C — Split Delivery)

### A. Scoped Agent Control Plane & Machine-Queryable Triage Surface
- **`agent-observer` (`ServiceAccount` + `ClusterRole`):** Read-only access across Kubernetes workloads, events, pod logs, Argo CD `Application` status, and observability HTTP APIs (PromQL, LogQL, TraceQL, Alertmanager `/api/v2/alerts`). Zero write privileges and zero Secret reads.
- **`agent-gitops-operator` (`ServiceAccount` + `ClusterRole`):** Scoped operational privileges (Argo CD refresh annotations, controlled rollout restarts, bounded diagnostic/backup Jobs, and existing `vault-operator` K8s auth for `secret/homelab/*`), while all persistent mutations flow exclusively through **GitOps PRs into `main`**.
- **Alertmanager Agent Triage Surface:** Alertmanager exposes structured firing/silenced alerts over `/api/v2/alerts` plus an in-cluster alert webhook sink so scheduled or on-demand ops agents can triage incidents programmatically.

### B. Zero-Overhead Native Kubernetes Guardrails (`ValidatingAdmissionPolicy`)
Using native CEL `ValidatingAdmissionPolicy` built directly into **K3s `v1.37.4`** (**0 MiB extra RAM**):
1. **Bounded Memory Limits:** Require `resources.limits.memory` on containers in workload/prototype namespaces (protecting `etcd`/`kubelet` alongside pinned Vulkan GTT on `beelink-amd`).
2. **PVC Size Guardrail:** Cap individual PVCs at `<= 60Gi` unless explicitly annotated `platform.homelab.local/large-pvc: "true"`.
3. **No Untrusted `hostPath` Mounts:** Block `hostPath` volumes in workload namespaces outside designated system/device-plugin namespaces.

### C. Pre-Existing Drift Cleanup
- Reconcile remaining `OutOfSync` state on `metallb` and root `Application/homelab` in Wave 1 so every active Argo CD app starts 100% `Synced` + `Healthy`.

---

## 2. Two-Phase Sub-Agent Implementation Plan (Ready for Swarm Execution)

Every wave executes in isolated `git worktree` feature branches (`../.worktrees/*`), opens a PR into `main`, and passes **orchestrator verification** (dry-run/manifest audit, quirk review, live post-merge health check, and worktree cleanup) before advancing.

### Phase A — Core Platform Completion & Hardening (Execute First)

| Wave | Scope & Deliverables | Target Agent | Key Verification Gate |
|---|---|---|---|
| **Wave 0** | Merge this validated design spec (`homelab_base` PR) | Human / Orchestrator | All 11/11 decisions merged to `homelab_base` `main` |
| **Wave 1** | **1A (`homelab_base` Ansible):** Dynamic `ttm.pages_limit`/`ttm.page_pool_size` (`OS_RAM - 18 GiB` floor) on `beelink-amd` + K3s `registries.yaml` on all 3 nodes.<br>**1B (`homelab-gitops` Foundations):** `longhorn-local-best-effort` `StorageClass`, Garage S3 buckets (`oci-registry`, `loki-chunks`, `tempo-traces`, `longhorn-backups`, `pg-backups`, `timescale-backups`, `vault-snapshots`), **`Zot` OCI Registry** (`registry.lab.beavertech.xyz`), automated Garage S3 backups (`Longhorn`, `pgBackRest`, `Vault Raft`), and `metallb`/`homelab` drift cleanup. | **1A:** Neon Medium<br>**1B:** Neon High | `ansible-playbook --check --diff`, push+pull test across all 3 nodes, Garage backup test, 100% green Argo CD |
| **Wave 2** | **Production Observability (`observability` ns):** Dedicated Strimzi `telemetry-kafka` KRaft (`longhorn-local-best-effort`, `24h/4GB` auto-prune) + `kube-prometheus-stack` (`20Gi`, `30d/15GB`) + Garage-S3 `Loki` (`14d`) & `Tempo` (`7d`) + Dual-Tier `OTel Agent -> Kafka -> OTel Ingestor` + Pocket ID OIDC `grafana.lab.beavertech.xyz` + Alertmanager rules + `amd-metrics` migration & retirement of `inference-telemetry`. | **Neon High** or **Helium High** | Log/trace transit through `telemetry-kafka`, zero lag, SSO login, 4 migrated GPU dashboards live, `inference-telemetry` pruned |
| **Wave 3** | **3A (`ai-platform`):** Promote/fix `dri-render-device-plugin` (`beelink-amd`, `count: 4`), `llama-swap` + `llama.cpp:server-vulkan` (`50Gi` PVC cache, `Qwen3-Embedding-0.6B` + `Qwen3-30B-A3B`/`Qwen3-4B`/`Gemma-3-4B-it` w/ idle unload), turnkey **`LiteLLM` Proxy** (`ai.lab.beavertech.xyz`, Crunchy Postgres + `pgvector`, OTel `gen_ai.*` traces -> `telemetry-kafka` -> `Tempo`), retire `inference-failover`.<br>**3B (`agent-ops`):** Scoped `agent-observer`/`agent-gitops-operator` RBAC + native `ValidatingAdmissionPolicy` guardrails. | **3A:** Neon High<br>**3B:** Neon Medium | Live `/v1/embeddings` + `/v1/chat/completions` on Vega 8, `gen_ai.*` trace in Tempo, admission policy dry-run rejects bad PVC/limit |
| **Wave 3.5** | **Phase A Architecture Portal Sync (`update-homelab-docs`):** Update LikeC4 models/views for Core Platform + publish to `https://docs.lab.beavertech.xyz/`. | Neon Medium | `npm run validate` (`--max-warnings 0`) & portal live |

*(Optional human step anytime after Wave 1A: lower `beelink-amd` BIOS UMA `16 GiB -> 1 GiB` and re-run Ansible to reclaim `+15 GiB` idle RAM for K3s and expand single-heap GTT to `44 GiB`.)*

---

### Phase B — ISA-95 Industrial Automation Learning Environment (Dedicated Follow-Up Phase)

| Wave | Scope & Deliverables | Target Agent | Key Verification Gate |
|---|---|---|---|
| **Wave 4A** | **OT Cell, Purdue Segmentation & Companion Compose:** `ot-cell` / `ot-idmz` / `it-mes` / `it-erp` namespaces + default-deny `NetworkPolicy` + MetalLB OT VIP `.242`, Python 3-station `plant-sim` (Modbus TCP `:5020–5022`), 3x `OpenPLC v4` (`plc-cnc`, `plc-assembly`, `plc-quality`), `asyncua` OPC UA Cell Server (Vault PKI certs), **FUXA** MIT Web SCADA (`scada.lab.beavertech.xyz`), optional `ignition` Maker overlay (w/ scoped `ignition-maker-lease-egress` `NetworkPolicy` caveat & computer-use agent recovery runbook), and K8s-agnostic companion `docker-compose.yml`. | **Helium High** or **Neon High** | `NetworkPolicy` blocks direct `ot-cell <-> it-mes`; macOS reaches VIP `.242`; `docker-compose` smoke test passes |
| **Wave 4B** | **Store-and-Forward, Historian, MES & ERP:** `ot-idmz` mTLS Mosquitto Sparkplug B + Toxiproxy conduits, Go EoN SQLite WAL Gateway, Go Sparkplug Historian Ingestor -> `it-mes` **TimescaleDB** (10Gi Longhorn + compression/retention + Garage S3 backups + Grafana OEE dashboards), **Node-RED** (`nodered.lab.beavertech.xyz`), and `it-erp` **Odoo 18 Community (`mrp`)** on Crunchy Postgres. | **Helium High** or **Neon High** | Simulated `ot-idmz` cut keeps L0–L2 running & spools to SQLite; restore reconciles zero-loss counts/OEE in TimescaleDB |
| **Wave 5** | **Phase B Architecture Portal Sync (`update-homelab-docs`):** Add ISA-95 Purdue views + dynamic OT/IT sequence diagrams to `homelab_base/docs/architecture/` and publish to `https://docs.lab.beavertech.xyz/`. | Neon Medium | `npm run validate` (`--max-warnings 0`) & portal live |
