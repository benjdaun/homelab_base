# Pillar 2 Design — Production Observability & Telemetry (Self-Managing Retention + OTel-Kafka Pipeline)

**Status:** **CONFIRMED (2/2 Decisions Locked)**  
**Goal:** Replace the ephemeral 2-hour `emptyDir` `inference-telemetry` PoC with a production-grade, **self-managing** observability plane (~15–30 GiB steady-state footprint) featuring a real **OpenTelemetry -> Dedicated Kafka -> OpenTelemetry -> LGTM** pipeline covering **cluster infrastructure**, **platform operators**, **AI/GPU inference**, **Go controllers / prototype apps**, and **ISA-95 industrial telemetry**.

---

## 1. Confirmed Architectural Decisions (`D-OBS-1` – `D-OBS-2`)

### `D-OBS-1`: Telemetry Stack, Dedicated Kafka Queue & Self-Managing Retention — **CONFIRMED (Option A1)**
- **Core Stack (`observability` namespace):** `kube-prometheus-stack` (Prometheus, Alertmanager, Grafana, `node-exporter`, `kube-state-metrics`) + Single-Binary **Loki** + Single-Binary **Tempo** + Dual-Tier **OpenTelemetry Collector** + Dedicated **Strimzi `telemetry-kafka`** KRaft broker (managed by `strimzi-system` operator with `watchAnyNamespace: true`).
- **Kafka-Buffered Push Pipeline vs. Direct Pull Bypass:**
  - *Push Signals (via Kafka):* `OTel Agent (DaemonSet)` collects pod logs + receives app/AI/OT **OTLP** spans, logs, and push metrics -> writes `zstd`-compressed `otlp_proto` records to `telemetry-kafka` (`telemetry.logs.otlp`, `telemetry.traces.otlp`, `telemetry.metrics.otlp`) -> `OTel Ingestor (Deployment)` consumes, applies tail-sampling/transforms, and writes to **Loki**, **Tempo**, and **Prometheus OTLP Receiver**.
  - *Direct Pull Bypass (never gated on Kafka):* Prometheus directly scrapes host/K8s control plane (`etcd`, `kubelet`), platform operators, Vega 8 GPU exporter, **Strimzi Kafka brokers + `kafka-exporter` consumer lag**, and **OTel Collector queue health** via `ServiceMonitor`/`PodMonitor`.
- **Self-Managing Storage Footprint (~15–30 GiB Steady-State, Zero Manual Pruning):**
  - **Loki (`s3://loki-chunks` on Garage S3 + `2Gi` WAL PVC):** Compactor auto-deletes chunks older than `14d` (`4 MB/s` ingest cap + healthcheck noise drop).
  - **Tempo (`s3://tempo-traces` on Garage S3 + `2Gi` WAL PVC):** Compactor auto-deletes trace blocks older than `7d`.
  - **Prometheus (`20Gi` PVC):** Dual TSDB retention (`30d` **or** `15GB`, whichever hits first).
  - **`telemetry-kafka` (`10Gi` PVC):** Dedicated 1-node KRaft broker (`-Xmx512m`, ~700 MiB pod RAM), auto-pruning topic segments at `24h` **or** `~4GB` total; legacy `kafka-demo` (`kafka-pki`) cleanly parked via `homelab-gitops#2`.

### `D-OBS-2`: Longhorn `best-effort` Data Locality, Pocket ID SSO Grafana, Alerting & Migration — **CONFIRMED (Option B + `dataLocality: best-effort`)**
- **Storage Backing (`Longhorn` with `dataLocality: best-effort`):**
  - Define a dedicated `StorageClass` (`longhorn-local-best-effort`: `numberOfReplicas: "2"`, `dataLocality: "best-effort"`) for `Prometheus` (`20Gi`), `telemetry-kafka` (`10Gi`), and Loki/Tempo/Grafana/Alertmanager WAL/state PVCs, scheduled via `nodeAffinity` onto `beelink-intel` and `dell` (keeping `beelink-amd` clear for SLMs).
  - *Why:* Keeps a local replica collocated with each active pod (eliminating east-west read traffic and cutting switch write hops) while retaining 2-replica node-failure survivability across the `10.10.0.0/24` switch fabric. Durable Loki/Tempo chunks remain on **3-node RF=3 Garage S3**.
- **SSO & Unified Cross-Signal Correlation (`grafana.lab.beavertech.xyz`):**
  - Native **Pocket ID OIDC** authentication (`admins` group -> Grafana `Admin` via Vault `ExternalSecret`) plus a scoped read-only ServiceAccount/token for ops agents.
  - Declaratively provisioned datasources linking **Prometheus exemplars <-> Tempo traces <-> Loki logs (`trace_id`)**, plus a read-only PostgreSQL datasource directly to `it-mes` **TimescaleDB** for ISA-95 OEE dashboards.
- **Alertmanager & `inference-telemetry` Consolidation:**
  - Ship `PrometheusRule` alerts covering Argo CD `OutOfSync`/`Degraded`, cert expiry, Vault seal, Longhorn/Garage health, `telemetry-kafka` lag, disk/thermals, OT EoN SQLite spool growth, and Ignition Maker lease health, routed by **Alertmanager** to an in-cluster **Agent Triage Webhook/Sink**.
  - Migrate the Radeon Vega 8 `amd-metrics` exporter and all 4 existing dashboards (`reliability-failover`, `user-experience`, `mac-gpu-engine`, `amd-gpu-engine`) into `observability`, then retire `applications/inference-telemetry.yaml`.
