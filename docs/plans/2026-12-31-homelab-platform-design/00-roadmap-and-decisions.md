# Homelab Platform End-State Design — Master Roadmap & Decision Log

**Date:** 2026-12-31  
**Branch / Worktree:** `design/homelab-platform-end-state` (`../.worktrees/homelab-base-platform-design`)  
**Execution Model:** Collaborative design in main session -> Implementation delegated to isolated **Neon / Helium** sub-agents per worktree/PR -> Verification & quirk audit by orchestrator before merge.

---

## 1. Platform Scope (All 5 Target Pillars)

| Pillar | Design Doc | Target Outcome | Status |
|---|---|---|---|
| **1. ISA-95 Industrial Automation Lab** | [01-isa95-industrial-automation.md](./01-isa95-industrial-automation.md) | Simulated 3-station factory (CNC, Assembly, Quality) across ISA-95 Levels 0–4, IT/OT segmentation, OPC UA/Modbus/MQTT Sparkplug B, TimescaleDB historian, FUXA + Ignition Maker overlay, Node-RED, Odoo, and reliability/chaos scenarios for Quebec SME consulting prep. | **Confirmed (4/4)** |
| **2. Production Observability (~30Gi Bounded)** | [02-observability-and-telemetry.md](./02-observability-and-telemetry.md) | Self-managing observability plane (~15–30 GiB steady-state) with `OTel Agent -> Dedicated Strimzi Kafka -> OTel Ingestor -> Prometheus/Loki/Tempo (Garage S3 + Longhorn best-effort)` covering infra, apps, GPU/SLM, and ISA-95 factory. | **Confirmed (2/2)** |
| **3. Local SLM & AI Engineering (`beelink-amd`)** | [03-ai-slm-and-rag-platform.md](./03-ai-slm-and-rag-platform.md) | Shrink BIOS UMA (`16G -> 1G`) + Ansible dynamic `ttm.pages_limit`/`ttm.page_pool_size` (`18 GiB` OS floor), `llama-swap` + `llama.cpp:server-vulkan` (`Qwen3-30B-A3B` MoE + embeddings), turnkey `LiteLLM` AI Gateway (OTel GenAI traces), and Crunchy `pgvector` RAG. | **Confirmed (2/2)** |
| **4. Core Platform Engineering / IDP & Go Controllers** | [04-idp-services-and-go-controllers.md](./04-idp-services-and-go-controllers.md) | Garage S3-backed `Zot` cluster OCI registry (`registry.lab.beavertech.xyz` + K3s `registries.yaml` on all 3 nodes), automated Garage S3 backups (Longhorn, `pgBackRest`, TimescaleDB, Vault Raft; Valkey deferred), and Go controller platform readiness (hands-on incubation). | **Confirmed (2/2)** |
| **5. Agentic Operations & Verification Guardrails** | [05-agentic-ops-and-delegation.md](./05-agentic-ops-and-delegation.md) | Scoped agent RBAC (`agent-observer`/`agent-gitops-operator`), Alertmanager triage API, native K8s `ValidatingAdmissionPolicy` guardrails, and two-phase Neon/Helium delivery (Phase A: Core Platform Waves 1–3 + Docs; Phase B: ISA-95 Wave 4 + Docs). | **Confirmed (1/1)** |

---

## 2. Cluster Hardware & Capacity Baseline (Measured Live)

| Node | CPU | Linux-Visible RAM (Current Usage) | GPU / Accelerator | Disk Capacity | Existing Pinned Roles |
|---|---|---|---|---|---|
| `beelink-amd` | 16 vCPU (Ryzen 7 5800H) | ~48 GiB (~19 GiB used, 16 GiB in BIOS UMA) | Radeon Vega 8 (`gfx90c`, `/dev/dri/renderD128`) | ~462 GB SSD | K3s CP+etcd, Longhorn, Garage (52Gi), Vulkan SLM |
| `beelink-intel` | 8 vCPU | ~32 GiB (~5.2 GiB used) | Integrated Intel | ~493 GB SSD | K3s CP+etcd, Longhorn, Garage (52Gi), Traefik VIP `.240`, Pocket ID |
| `dell` | 4 vCPU | ~32 GiB (~4.3 GiB used) | Integrated Intel | ~241 GB SSD | K3s CP+etcd, Longhorn, Garage (52Gi), Argo CD, Vault |
| **Total** | **28 vCPU** | **~112 GiB OS RAM (~83 GiB free)** | **Vega 8 UMA/GTT** | **~1.2 TB SSD** | MetalLB Pool: `.240` used, **`.241–.250` free** |

*Pre-existing cluster drift noted for cleanup/verification during implementation:*
- `inference-telemetry` is currently an ephemeral 2h `emptyDir` PoC Prometheus.
- `localRegistry` is localhost-only (`127.0.0.1:5050` on `beelink-amd`).
- `kafka-demo` (`kafka-pki` / `orders`) has been cleanly parked via `homelab-gitops#2` ([README.md](/Users/benjdaun/workspace/homelab-gitops/workloads/kafka-pki-demo-inactive/README.md)) and `strimzi` migrated to `strimzi-system` (`watchAnyNamespace: true`, `Synced`/`Healthy`). Remaining Argo CD drift to inspect/clean up: `metallb` and root `homelab` (`OutOfSync`).

---

## 3. Complete Decision Log & Checklist (All Pillars)

### Process & Constraints
| ID | Pillar | Decision Topic | Confirmed Choice / Scope | Status |
|---|---|---|---|---|
| `D-PROC-1` | Process | Sub-agent delegation & QA | Design in main session -> delegate implementation slices to **Neon / Helium** sub-agents in isolated `git worktree` branches -> orchestrator verifies design intent & quirks before PR merge. | **Confirmed** |
| `D-PROC-2` | Process | Living decision docs | Maintain all architectural decisions continuously in `docs/plans/2026-12-31-homelab-platform-design/*.md`. | **Confirmed** |

### Pillar 1: ISA-95 Industrial Automation Lab
| ID | Decision Topic | Choice / Open Question | Status |
|---|---|---|---|
| `D-OT-1` | Deployment & IT/OT Network Segmentation | **Option A:** Run live in K3s across Purdue-zone namespaces (`ot-cell`, `ot-idmz`, `it-mes`, `it-erp`) enforced by default-deny `NetworkPolicy` + dedicated MetalLB OT Engineering VIP (`192.168.0.242` for macOS OpenPLC Editor), paired with a K8s-agnostic companion `docker-compose.yml` for SME single-box & CI SIL portability. | **Confirmed** |
| `D-OT-2` | Level 0–1 SIL Boundary, PLC Topology & Protocol Chain | **Option A:** 1 Python 3-station physics simulator (`plant-sim`, Modbus TCP `:5020–5022`) -> 3 per-station OpenPLC Runtime v4 containers (`plc-cnc` in ST, `plc-assembly` in LD, `plc-quality` in FBD) -> `asyncua` OPC UA Cell Server (Vault PKI X.509, subscribed by Ignition) + Sparkplug B EoN publisher to `ot-idmz` Mosquitto. | **Confirmed** |
| `D-OT-3` | Store-and-Forward Buffering, Historian & Chaos Scenarios | **Option A:** Go Sparkplug B EoN Gateway with bounded SQLite WAL ring-buffer (1Gi PVC) in `ot-cell` + deterministic Go Sparkplug Historian Ingestor (idempotent `ON CONFLICT DO NOTHING` + OEE continuous-aggregate refresh) in `it-mes` + Node-RED focused on MES/Odoo ERP workflows + Toxiproxy conduits & `plant-sim` fault API (portable across Compose & K3s). | **Confirmed** |
| `D-OT-4` | Level 2 (FUXA + Ignition Maker), L3 (TimescaleDB) & L4 (Odoo) Strategy | **Option A1 (with Maker License):** Always-on FOSS **FUXA** (MIT) at Level 2 (`scada.lab.beavertech.xyz`, 100% air-gapped) + dedicated `timescaledb` StatefulSet (10Gi Longhorn, compression/retention) + Crunchy Postgres for Odoo 18 Community (`mrp`) on `beelink-intel`/`dell` + optional on-demand **`ignition` Maker overlay** (Vault leased key, scoped `:443` `ignition-maker-lease-egress` `NetworkPolicy` caveat, non-commercial guardrail, and computer-use agent lease-crash recovery runbook). | **Confirmed** |

### Pillar 2: Production Observability (~30Gi Bounded Storage)
| ID | Decision Topic | Choice / Open Question | Status |
|---|---|---|---|
| `D-OBS-1` | Telemetry Stack, Kafka Buffer & Self-Managing Retention | **Option A1:** `kube-prometheus-stack` (`20Gi` SSD PVC, `30d`/`15GB` dual watermark) + Garage S3-backed `Loki` (`14d` auto-compacted) & `Tempo` (`7d` auto-compacted) + Dual-Tier `OTel Agent -> Dedicated Strimzi telemetry-kafka KRaft (24h/4GB auto-pruned) -> OTel Ingestor`, with direct Prometheus scrape bypass for infra & Kafka/OTel meta-monitoring; `kafka-demo` (`kafka-pki`) parked via PR when unused. | **Confirmed** |
| `D-OBS-2` | Volume Placement, Pocket ID SSO Grafana, Alerts & Migration | **Option B (with `dataLocality: best-effort`):** Dedicated Longhorn `StorageClass` (`longhorn-local-best-effort`, 2 replicas, `dataLocality: best-effort`) on `beelink-intel`/`dell` for Prometheus (`20Gi`), `telemetry-kafka` (`10Gi`), and WALs + native Pocket ID OIDC on `grafana.lab.beavertech.xyz` (linking Prometheus, Loki, Tempo & `it-mes` TimescaleDB) + Alertmanager agent triage sink + full migration/retirement of `inference-telemetry`. | **Confirmed** |

### Pillar 3: Local SLM Serving (`beelink-amd`) & AI Engineering
| ID | Decision Topic | Choice / Open Question | Status |
|---|---|---|---|
| `D-AI-1` | `beelink-amd` GPU Memory Strategy & Device Plugin Fix | **Option A:** Shrink BIOS UMA `16 GiB -> 1 GiB` post-design + codify Ansible `kernelstub` `ttm.pages_limit` & `ttm.page_pool_size` dynamically reserving an `18 GiB` OS floor (`29 GiB` GTT pre-BIOS -> `44 GiB` GTT post-BIOS = `~45 GiB` Vulkan pool either way) + promote `dri-render-device-plugin` to `platform/` pinned to `beelink-amd` with `count: 4` slots; 24/7 `loadgen` removed (`homelab-gitops#3`). | **Confirmed** |
| `D-AI-2` | SLM/Embedding Runtime, Model Cache, AI Gateway & `pgvector` | **Option B:** `llama-swap` + `llama.cpp:server-vulkan` on `beelink-amd` (`50Gi` declarative PVC cache, `Qwen3-Embedding-0.6B` always warm, `Qwen3-30B-A3B`/`Qwen3-4B`/`Gemma-3-4B-it` hot-swapped w/ idle GTT `ttl` unload) + turnkey **`LiteLLM` Proxy** (`ai.lab.beavertech.xyz`, Crunchy Postgres, Mac/local/cloud routing, built-in OTel `gen_ai.*` traces -> `telemetry-kafka` -> `Tempo`) + Crunchy `pgvector` RAG; retires PoC `inference-failover`. | **Confirmed** |

### Pillar 4: Core Platform Engineering (IDP) & Go Controllers
| ID | Decision Topic | Choice / Open Question | Status |
|---|---|---|---|
| `D-IDP-1` | Cluster OCI Registry, Backing Cache & S3 Backups | **Option C:** Garage S3-backed **`Zot`** OCI Registry (`registry.lab.beavertech.xyz`, Vault auth, UI + GC) + Ansible K3s `registries.yaml` across all 3 nodes (retiring `127.0.0.1:5050`) + automated Garage S3 backups (Longhorn `BackupTarget`, Crunchy `pgBackRest`, TimescaleDB & Vault Raft nightly `CronJob`s). **`Valkey` deferred** (YAGNI until a prototype needs caching). | **Confirmed** |
| `D-IDP-2` | Custom Go Controller Targets & Ownership | **Option C (Loose Specs / Incubation):** Sub-agents deliver 100% of the platform plumbing (`Zot` + `registries.yaml`, OTel/Prometheus, Vault/Garage APIs, Toxiproxy) while keeping Go controller design & coding open for hands-on experimentation later (loose concepts: `AppSlice` & `OTFaultScenario`). | **Confirmed** |

### Pillar 5: Agentic Operations, Guardrails & Implementation Waves
| ID | Decision Topic | Choice / Open Question | Status |
|---|---|---|---|
| `D-OPS-1` | Agentic Ops Plane, Admission Guardrails & Sub-Agent Waves | **Option C (Split Delivery):** Full scoped agent RBAC (`agent-observer` / `agent-gitops-operator`) + Alertmanager agent triage API + zero-overhead native K8s `ValidatingAdmissionPolicy` guardrails + `metallb`/`homelab` drift cleanup, delivered in **two stabilized phases**: **Phase A** (Core Platform: Waves 1–3 + Docs) first, followed by **Phase B** (ISA-95 Factory: Wave 4 + Docs). | **Confirmed** |
