# Pillar 1 Design — ISA-95 Industrial Automation Learning Environment

**Status:** **CONFIRMED (4/4 Decisions Locked)**  
**Goal:** Build a realistic, reproducible simulated manufacturing environment (CNC Machining -> Assembly -> Quality Inspection) loosely following **ISA-95 / Purdue Model** and **NIST SP 800-82** OT security principles, preparing for manufacturing SME consulting in Quebec while integrating cleanly with the homelab's observability, Go controller, and local AI capabilities.

---

## 1. Confirmed Architectural Decisions (`D-OT-1` – `D-OT-4`)

### `D-OT-1`: Deployment & IT/OT Network Segmentation — **CONFIRMED**
- **Live Homelab Execution (K3s Purdue Namespaces + Default-Deny `NetworkPolicy`):**
  - `ot-cell` (Levels 0–2): Python 3-station physics plant twin, 3x OpenPLC Runtime v4, `asyncua` OPC UA Cell Server, Go Sparkplug B EoN Store-and-Forward Gateway, **FUXA** web SCADA/HMI (always-on), and optional **Ignition Maker** overlay. **Zero runtime dependency** on `it-mes`, `it-erp`, or cloud connectivity for production control.
  - `ot-idmz` (Level 3.5 Conduit): Eclipse Mosquitto (MQTT + Sparkplug B over mTLS via `cert-manager` / Vault PKI) + Toxiproxy chaos conduit. Sole permitted L4 conduit between `ot-cell` and `it-mes`.
  - `it-mes` (Level 3): Deterministic Go Sparkplug Historian Ingestor, **TimescaleDB** Industrial Historian, **Node-RED**, and cross-cutting Grafana access.
  - `it-erp` (Level 4): **Odoo 18 Community Edition (`mrp`)** + Crunchy Postgres HA.
  - **OT Engineering Workstation Conduit:** Dedicated MetalLB LAN VIP (`192.168.0.242`, isolated from Traefik IT VIP `.240`) exposing OpenPLC Editor upload/debug ports, Modbus inspection, and OPC UA browsing directly to the Command Center Mac.
- **SME & CI Portability:** Companion K8s-agnostic `docker-compose.yml` for single-box Linux IPC deployments and GitHub Actions SIL tests.

### `D-OT-2`: Level 0–1 SIL Boundary, PLC Topology & Protocol Chain — **CONFIRMED**
- **Level 0 (`plant-sim` Python asyncio service):** Physics-only 3-station simulator (CNC Machining, Assembly, Quality Inspection) + conveyor part handoffs + physical fault hooks at a 50–100 ms tick over 3 **Modbus TCP** slave endpoints (`:5020` CNC, `:5021` Assembly, `:5022` Quality).
- **Level 1 (`plc-cnc`, `plc-assembly`, `plc-quality`):** 3 independent **OpenPLC Runtime v4** containers executing true station state machines and line interlocks, allowing side-by-side practice of **Structured Text**, **Ladder Diagram**, and **Function Block Diagram** in OpenPLC Editor on macOS plus independent per-station PLC rollouts/rollbacks.
- **Protocol Chain:**
  - `L0 <-> L1`: **Modbus TCP** (`pymodbus` <-> OpenPLC v4).
  - `L1 -> L2`: **OPC UA** (`asyncua` Cell Information Model Server exposing `Factory -> Line1 -> {CNC, Assembly, Quality}` with typed state, counts, cycle duration, temperature, kWh, fault codes, downtime reasons, accept/reject counts, active work order, and Vault PKI X.509 certs).
  - `L2 -> L3.5 -> L3`: **MQTT Sparkplug B** (`NBIRTH`, `DBIRTH`, `NDATA`, `DDATA`, `NDEATH`, `DDEATH`, `DCMD`) over mTLS.

### `D-OT-3`: Store-and-Forward Buffering, Historian Ingestion & Chaos Mechanism — **CONFIRMED**
- **OT Edge (`ot-cell`):** Go Sparkplug B EoN Gateway with a bounded **SQLite WAL ring-buffer** (1Gi PVC) stamping true `source_ts` + monotonic `(boot_id, seq)` before publishing (QoS 1), spooling locally during outages (exporting Prometheus buffer-fill metrics), and replaying backlogs with Sparkplug `is_historical=true`.
- **IT Historian (`it-mes`):** Deterministic Go Sparkplug Historian Ingestor writing idempotent batches (`INSERT ... ON CONFLICT (station_id, metric, source_ts, seq) DO NOTHING`) into TimescaleDB hypertables + refreshing OEE continuous aggregates on late-arriving replay windows; **Node-RED** handles Level 3 <-> Level 4 Odoo ERP work-order sync, Sparkplug `DCMD` commands, and protocol integration workflows.
- **Portable Fault Injection:** Lightweight **Toxiproxy** proxies (`ot-cell -> ot-idmz` MQTT, `it-mes -> TimescaleDB`) + `plant-sim` fault API, usable identically in `docker-compose.yml` and K3s (and drivable via a custom Go `OTFaultScenario` controller).

### `D-OT-4`: Level 2 SCADA (`FUXA` + `Ignition Maker` Overlay), L3/L4 Databases & Caveats — **CONFIRMED (Option A1 w/ Maker License)**
- **Always-On Level 2 FOSS SCADA (`ot-cell`):** **FUXA** (MIT license, ~150 MiB RAM, JSON HMI layouts committed in Git, exposed at `scada.lab.beavertech.xyz` behind `oauth2-proxy`) provides continuous, 100% air-gapped local OT supervisory control and commercial-demo-safe visualization.
- **Level 3 & Level 4 Databases & Node Placement (`beelink-intel` / `dell`):**
  - `nodeAffinity` prefers `beelink-intel` and `dell` for stateful/heavy manufacturing tiers so `beelink-amd` retains maximum CPU/RAM headroom for local SLMs.
  - **Level 3 Historian:** Dedicated `timescale/timescaledb:latest-pg17` `StatefulSet` in `it-mes` (10Gi Longhorn PVC, hypertable compression after 24h, 30-day raw chunk drop policy, 1-year hourly OEE continuous aggregates, nightly backup to Garage S3).
  - **Level 4 ERP:** **Odoo 18 Community (`mrp`)** at `odoo.lab.beavertech.xyz` backed by Crunchy `PostgresCluster` (`pgBackRest` to Garage S3); **Node-RED** at `nodered.lab.beavertech.xyz` behind `oauth2-proxy`.
- **Optional On-Demand Ignition Overlay & Compose Profile (`IGNITION_EDITION=maker`):**
  - Configured with `IGNITION_EDITION=maker`, `ACCEPT_IGNITION_EULA=Y`, JVM shutdown flag `-Dignition.license.leased-activation-terminate-sessions-on-shutdown=true`, and `IGNITION_LICENSE_KEY` + `IGNITION_ACTIVATION_TOKEN` pulled from **Vault** (`secret/homelab/ignition`) via `ExternalSecret`.

---

## 2. Documented Ignition Maker Network, Licensing & Agent-Recovery Caveats

> [!IMPORTANT]
> These constraints MUST be preserved in runbooks, `NetworkPolicy` manifests, and architecture docs (`docs.lab.beavertech.xyz`).

1. **Strict Non-Commercial / Personal Learning Guardrail:**
   - Per the [Inductive Automation Master SLA](https://inductiveautomation.com/ignition/license), **Maker Edition** (`IGNITION_EDITION=maker`) is strictly for personal, non-commercial educational study. Keep the `ignition` overlay **disabled** (using **FUXA** + **Grafana**) during any commercial Quebec SME consulting demos or client PoCs (or explicitly override `IGNITION_EDITION=standard` 2-hour trial for legitimate software evaluation).
2. **Scoped `ot-cell` Egress `NetworkPolicy` Exception (`ignition-maker-lease-egress`):**
   - Unlike the rest of `ot-cell` (which enforces **zero outbound internet egress**), enabling the `ignition` Maker overlay applies a narrowly-scoped `NetworkPolicy` (`podSelector: app.kubernetes.io/name=ignition` ONLY) allowing:
     - UDP/TCP `:53` to `kube-system/kube-dns`
     - Outbound TCP `:443` for hourly leased-license renewals against `https://licensing.inductiveautomation.com/v1-activation/leased/activate` and `/nonce`.
   - **72-Hour Offline Buffer & Chaos Interaction:** All other `ot-cell` pods (`plant-sim`, `plc-*`, `opcua-server`, `eon-gateway`, `fuxa`) retain 0% internet egress. If full WAN air-gapping is simulated across the host/router for >72 hours (timeout for Maker keys issued on/after July 20, 2026), Ignition Maker reverts to stopped Trial Mode while FUXA, OpenPLC, OPC UA, and EoN store-and-forward continue operating unaffected.
3. **Unclean Crash / Zombie Lease Lockout & Computer-Use Agent Recovery Runbook:**
   - **Failure Mode:** If the node hosting Ignition suffers hard power loss or the pod receives `SIGKILL`/OOMKill before `-Dignition.license.leased-activation-terminate-sessions-on-shutdown=true` can run, IA's cloud licensing service continues marking the 8-character leased key as active ("in use") for up to 72 hours and rejects reactivation on pod restart.
   - **Detection Signal:** Ignition Gateway health/system tag `System/Gateway/Licenses/<Key>/Status != "Active"` or `ConsecutiveErrorCount > 3` (or Gateway log leased-activation conflict error).
   - **Computer-Use / Browser Agent Recovery Procedure:**
     1. Sign in to `https://account.inductiveautomation.com` (Leased License / Session portal).
     2. Locate the 8-character Maker License Key, inspect active leased sessions, and click **Terminate / Invalidate Session** on the stale container session.
     3. Trigger leased reactivation in the Ignition Gateway (`Config -> Licensing`) or roll `Deployment/StatefulSet ignition` in `ot-cell`, then verify `Status == "Active"`.

---

## 3. Official Reference Links
- [Inductive Automation Master Software License Agreement](https://inductiveautomation.com/ignition/license)
- [Ignition Maker Edition Overview](https://inductiveautomation.com/ignition/maker-edition)
- [Ignition 8.3 Docs — Ignition Maker Edition & Supported Modules](https://www.docs.inductiveautomation.com/docs/8.3/other-editions/ignition-maker-edition)
- [Ignition 8.3 Docs — Licensing and Activation](https://www.docs.inductiveautomation.com/docs/8.3/platform/licensing-and-activation)
- [Ignition 8.3 Docs — Leased Licensing (Hourly Check-In, 72h Timeout & Crash Recovery)](https://www.docs.inductiveautomation.com/docs/8.3/platform/licensing-and-activation/leased-licensing)
- [Ignition Docs — Docker Image (`IGNITION_EDITION` & Leased Env Vars)](https://www.docs.inductiveautomation.com/docs/8.1/platform/docker-image)
- [FUXA — MIT-Licensed Web SCADA/HMI](https://github.com/frangoteam/FUXA)
