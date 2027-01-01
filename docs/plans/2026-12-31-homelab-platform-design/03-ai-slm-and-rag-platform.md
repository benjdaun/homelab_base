# Pillar 3 Design — Local SLM Serving (`beelink-amd`) & AI Engineering Layer

**Status:** **CONFIRMED (2/2 Decisions Locked)**  
**Deep Research Reference:** [vega8-uma-gtt-vulkan-moe-inference.md](../../research/vega8-uma-gtt-vulkan-moe-inference.md)  
**Goal:** Evolve the `inference-failover` PoC into a fast, memory-safe local AI serving & RAG platform on `beelink-amd` (Ryzen 7 5800H / Radeon Vega 8 `gfx90c`, 64 GiB DDR4-3200).

---

## 1. Confirmed Architectural Decisions (`D-AI-1` – `D-AI-2`)

### `D-AI-1`: `beelink-amd` Unified Memory Topology & GPU Device Plugin Fix — **CONFIRMED (Option A)**
- **Post-Design BIOS Change (Non-Blocking):** Lower `beelink-amd` UEFI/BIOS **UMA Frame Buffer Size** from `16 GiB` to **`1 GiB`** (or `512 MiB`) after design completes, reclaiming **`+15 GiB`** of OS-visible RAM for Linux/Kubernetes (`47 GiB -> ~62 GiB`).
- **Dynamic, OOM-Safe Ansible TTM Calculation (`homelab_base` `node-base`):**
  - Configure Pop!_OS `kernelstub` idempotently on `beelink-amd` to set **`ttm.pages_limit`** and **`ttm.page_pool_size`** dynamically from `ansible_memtotal_mb` by reserving a fixed **`18 GiB` host OS safety floor** (`GTT_pages = (OS_Total_RAM - 18 GiB) / 4 KiB`; do *not* use deprecated `amdgpu.gttsize`).
  - *Pre-BIOS flip (`~47 GiB` OS RAM):* Sets GTT = `~29 GiB` (`16 GiB` UMA + `29 GiB` GTT = **`45 GiB` Vulkan pool**, `18 GiB` K3s/etcd floor).
  - *Post-BIOS flip (`~62 GiB` OS RAM):* Re-running Ansible updates GTT = **`44 GiB`** (`1 GiB` UMA + `44 GiB` GTT = **`45 GiB` single-heap Vulkan pool**, `18 GiB` K3s/etcd floor).
- **Platform GPU Device Plugin & PoC Cleanup:**
  - 24/7 synthetic `loadgen` removed via `homelab-gitops#3`.
  - Promote `dri-render-device-plugin` into `platform/` pinned strictly to `kubernetes.io/hostname: beelink-amd` with **`count: 4`** shared slots on `/dev/dri/renderD128` + explicit K8s `resources.limits.memory` on inference pods.

### `D-AI-2`: `llama-swap` + `llama.cpp:server-vulkan` + Turnkey `LiteLLM` Proxy + Crunchy `pgvector` — **CONFIRMED (Option B)**
- **Multi-Model Vulkan Engine (`ai-platform` namespace on `beelink-amd`):**
  - Pair `llama.cpp:server-vulkan` (`-ngl 99 -fa on -ctk q8_0 -ctv q8_0 --load-mode auto`) with **`llama-swap`** (tiny single-binary Go supervisor).
  - Keeps **`Qwen3-Embedding-0.6B` (`~640 MB`, 32K ctx)** permanently warm in a resident group for `<30 ms` RAG embeddings, while dynamically loading **`Qwen3-30B-A3B` (`Q4_K_M`, ~15–20 tok/s flagship MoE)**, **`Qwen3-4B`**, or **`Gemma-3-4B-it` (multimodal)** on demand and **auto-unloading idle chat models after a `ttl` (e.g. 15m)** so GTT RAM returns cleanly to Linux/K3s.
- **Declarative Model Cache (Eliminating Manual SSH `hostPath`):**
  - Store GGUFs on a `50Gi` `local-path` PVC on `beelink-amd` populated declaratively by an idempotent SHA256-verified model-sync Job (with optional Garage S3 `s3://ai-models/` mirror).
- **Turnkey AI Gateway (`LiteLLM Proxy` at `ai.lab.beavertech.xyz`):**
  - Backed by a **Crunchy `PostgresCluster`** (with `pgBackRest` to Garage S3), providing one OpenAI-compatible API across **Primary Mac Host <-> `beelink-amd` (`llama-swap`) <-> Cloud Providers (e.g. Gemini API key from Vault)**, virtual API keys per app/agent, spend/token tracking, and built-in **OpenTelemetry `gen_ai.*` traces** routed into `OTel Agent -> telemetry-kafka -> Tempo`.
  - Retire the PoC `inference-failover` controller/gateway once `ai-platform` is verified live (building a custom Go AI gateway remains an optional future learning project).
- **Standard RAG Vector Store:** Crunchy Data Postgres 16 already ships `/usr/pgsql-16/share/extension/vector.control` (`pgvector`) out of the box—used as the standard relational + vector RAG store for prototype apps and the ISA-95 shop-floor AI copilot.
