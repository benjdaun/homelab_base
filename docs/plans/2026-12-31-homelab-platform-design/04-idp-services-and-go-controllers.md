# Pillar 4 Design — Core Platform Engineering (IDP) Services & Custom Go Controllers

**Status:** **CONFIRMED (2/2 Decisions Locked)**  
**Goal:** Close the remaining Internal Developer Platform (IDP) gaps needed for fast Go controller development, cloud-portable product prototyping, and ISA-95 container builds—without heavyweight enterprise bloat—while leaving custom Go controller implementation open for hands-on incubation.

---

## 1. Confirmed Architectural Decisions (`D-IDP-1` – `D-IDP-2`)

### `D-IDP-1`: Cluster OCI Registry & Automated Garage S3 Backups (`Valkey` Deferred) — **CONFIRMED (Option C)**
- **Cluster-Wide OCI Registry (`Zot` at `https://registry.lab.beavertech.xyz`):**
  - CNCF single-Go-binary OCI registry (~40 MiB RAM) backed directly by Garage S3 (`s3://oci-registry/`), with Let's Encrypt TLS, push/pull auth synced from Vault via `ExternalSecret`, built-in Web UI, and automatic garbage collection.
  - Configure `/etc/rancher/k3s/registries.yaml` across all 3 nodes (`beelink-amd`, `beelink-intel`, `dell`) via `homelab_base` Ansible so every node pulls cleanly (retiring `127.0.0.1:5050` on `beelink-amd`).
- **Automated Garage S3 Backups (Bounded Retention):**
  - **Longhorn `BackupTarget`:** `s3://longhorn-backups/` (daily snapshots + weekly backups, retain 3).
  - **Crunchy `pgBackRest`:** `s3://pg-backups/` (Pocket ID, LiteLLM, Odoo, prototype DBs).
  - **TimescaleDB & Vault Raft Snapshots:** Nightly compressed `CronJob`s to `s3://timescale-backups/` and `s3://vault-snapshots/` (7–14d rolling retention).
- **Caching Deferred (YAGNI):** Skip standing up `Valkey` now; provision per-app only when a specific prototype needs caching or queues.

### `D-IDP-2`: Custom Go Kubernetes Controllers (Incubation / Hands-On Ownership) — **CONFIRMED (Option C, Loose Specs)**
- **Platform Readiness Only During Rollout:** Sub-agents deliver 100% of the underlying platform plumbing (`Zot` cluster registry + K3s `registries.yaml`, `ServiceMonitor` / OTel Kafka-Tempo pipeline, Vault/Garage APIs, Toxiproxy conduits) **without** pre-building custom Go controllers, leaving controller design and implementation for hands-on experimentation.
- **Loose Incubation Concepts (Future Exploration):**
  - *`AppSlice` (IDP Prototyping Bootstrapper):* Declaratively reconcile Namespace + Crunchy Postgres (`pgvector`) + Garage S3 bucket + Vault `ExternalSecret` + Traefik/SSO Ingress with finalizer cleanup.
  - *`OTFaultScenario` (ISA-95 Reliability Controller):* Declaratively trigger Toxiproxy / `NetworkPolicy` / `plant-sim` fault drills and verify zero lost production records in TimescaleDB after recovery.
