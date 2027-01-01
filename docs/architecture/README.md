# Homelab Architecture Portal (LikeC4)

Interactive C4 architecture-as-code documentation for the **3-node HA K3s Private Development Platform** (`v1.37.4+k3s1`, 39 Argo CD apps), built with [LikeC4](https://likec4.dev/) and served at **https://docs.lab.beavertech.xyz/** (protected by Pocket ID SSO via `oauth2-proxy`). The companion standalone **Homelab Guided Tour** lives under `docs/tour/` and is served at **https://docs.lab.beavertech.xyz/tour/** (preserved via `--exclude "tour/*"` in `publish.sh`).

## Prerequisites

- **Node.js v24.x** (e.g. `v24.15.0` via nvm; required by `likec4@1.62.0`)

```bash
export PATH="/Users/benjdaun/.nvm/versions/node/v24.15.0/bin:$PATH"
```

## Quick Commands

Run from `docs/architecture/`:

| Command | Purpose |
| --- | --- |
| `npm run dev` | Start local live-reloading LikeC4 viewer & visual layout editor (`likec4 start`) |
| `npm run validate` | Validate syntax, references, icons, and WASM layouts with `--max-warnings 0` |
| `npm run build` | Clean and build static portal into `dist/` (`--base / --use-hash-history --no-build-webcomponent`) |
| `npm run preview` | Preview the production static build locally |
| `npm run export:all` | Regenerate Mermaid (`.mmd`), Graphviz (`.dot`), DrawIO (`.drawio`), and JSON (`model.json`) into `exports/` |
| `npm run publish` | Validate, build `dist/`, and atomically sync directly to Garage S3 (`s3://docs/` at `https://s3.lab.beavertech.xyz`) |

## Modular Source Layout

LikeC4 automatically merges all `.c4` files across subdirectories. Subsystems and workloads attach cleanly to the top-level `homelab` platform using `extend homelab { ... }`:

```text
docs/architecture/
├── likec4.config.json          # Project metadata (homelab-platform), defaults, exclusions
├── spec.c4                     # Element kinds, deployment kinds, relationship kinds, colors, tags
├── model/
│   ├── landscape.c4            # Operator, Command Center Mac, external perimeter, homelab & clusterCore (incl. Strimzi)
│   ├── platform-gitops.c4      # Argo CD (39 apps) & GitOps relationships (via extend homelab)
│   ├── platform-edge.c4        # MetalLB (.240 Traefik, .242 OT VIP), Traefik, cert-manager, trust-manager, Docs & Tour Portal
│   ├── platform-identity.c4    # Pocket ID v3, Crunchy Postgres HA (pgBackRest repo2), oauth2-proxy
│   ├── platform-secrets.c4     # HashiCorp Vault 2.2.3, nightly S3 backup CronJob, External Secrets Operator
│   ├── platform-storage.c4     # Longhorn v1.7.1 (best-effort SC + S3 backups), Garage v2.6.0 (9 buckets), Zot OCI Registry
│   ├── platform-telemetry.c4   # Production observability: OTel Agent -> telemetry-kafka -> OTel Ingestor -> LGTM + Grafana OIDC/TimescaleDB + view 06
│   ├── platform-ai.c4          # dri-render-device-plugin, llama-swap Vulkan, LiteLLM Proxy, Crunchy pgvector + views 07 & 07b
│   └── platform-agent-ops.c4   # agent-observer, agent-gitops-operator, 3 native ValidatingAdmissionPolicies + view 08
├── workloads/
│   ├── isa95-factory.c4        # Phase B ISA-95 Industrial Automation Lab (Purdue L0-L4, OT PKI, VIP .242, S&F) + views 09 & 09b
│   └── kafka-lab.c4            # Parked Kafka 4.4.0 KRaft mTLS CA rotation lab + views 05 & 05b
├── deployment/
│   └── physical-network.c4     # Dual-network split (Wi-Fi LAN vs Switch mesh), 3 Pop!_OS nodes, dynamic TTM GTT, registries.yaml
├── views/
│   ├── overview.c4             # index (01 Platform Landscape) & platform-containers (02 Core Platform Services)
│   ├── physical.c4             # physical-network (03 Physical Hardware & Dual-Network Deployment)
│   └── ingress-sso.c4          # ingress-sso-flow (04 Ingress, TLS & SSO Auth Sequence)
├── exports/                    # Generated Mermaid, Graphviz DOT, DrawIO, and JSON model exports
└── publish.sh                  # Fetches docs-publisher key from Vault and syncs dist/ to Garage S3 (`s3://docs/`)
```

## Views Implemented

| View ID | Title | Type | Source File |
| --- | --- | --- | --- |
| `index` | 01 — Homelab Platform Landscape | Element (C4 L1–2) | `views/overview.c4` |
| `platform-containers` | 02 — Core Platform Services (C4 L2) | Element (C4 L2) | `views/overview.c4` |
| `physical-network` | 03 — Physical Hardware & Dual-Network Topology | Deployment | `views/physical.c4` |
| `ingress-sso-flow` | 04 — Ingress, TLS & SSO Authentication Flow | Dynamic (Sequence) | `views/ingress-sso.c4` |
| `secrets-kafka-pki` | 05 — Secrets, Vault PKI & Kafka mTLS Rotation | Element | `workloads/kafka-lab.c4` |
| `kafka-ca-rotation-flow` | 05b — Kafka Zero-Downtime CA Rotation Flow | Dynamic (Sequence) | `workloads/kafka-lab.c4` |
| `observability-pipeline` | 06 — Production Observability & OTel-Kafka Pipeline | Element | `model/platform-telemetry.c4` |
| `ai-platform` | 07 — AI & Local SLM Platform (beelink-amd) | Element | `model/platform-ai.c4` |
| `ai-inference-flow` | 07b — LiteLLM Routing, Vulkan SLM & GenAI Tracing Flow | Dynamic (Sequence) | `model/platform-ai.c4` |
| `agent-ops-guardrails` | 08 — Agentic Operations & Admission Guardrails | Element | `model/platform-agent-ops.c4` |
| `isa95-purdue-architecture` | 09 — ISA-95 Purdue Industrial Automation Lab | Element | `workloads/isa95-factory.c4` |
| `isa95-store-forward-flow` | 09b — ISA-95 OT/IT Store-and-Forward & Chaos Sequence | Dynamic (Sequence) | `workloads/isa95-factory.c4` |

## Adding a New Service / Workload

To document a new platform subsystem or workload without touching existing monolithic files:

1. **Create a new `.c4` file** under `model/platform-<domain>.c4` (for core platform services) or `workloads/<name>.c4` (for PoC/application workloads) and attach it via `extend homelab`:

   ```c4
   model {
     extend homelab {
       myWorkload = subsystem 'My New Workload' {
         #poc
         technology 'Kubernetes • Namespace my-workload'
         summary 'Short one-line purpose of the workload.'

         api = service 'My API' {
           technology 'Go / HTTP :8080'
           summary 'Handles incoming requests.'
         }
       }
     }

     // Own all cross-cutting relationships here (avoid duplicating edges elsewhere)
     homelab.ingress.traefik -[https]-> homelab.myWorkload.api 'Routes my-app.lab.beavertech.xyz (ForwardAuth)'
     homelab.myWorkload.api -[replication]-> homelab.storage.longhorn 'Persists application state'
   }

   views {
     view my-workload {
       title '09 — My New Workload'
       include homelab.ingress.traefik, homelab.myWorkload.*, homelab.storage.longhorn
       autoLayout LeftRight 110 80
     }
   }
   ```

2. **Wire drill-downs** in `views/overview.c4` (`index` and `platform-containers`) with `include homelab.myWorkload with { navigateTo my-workload }`, and optionally map node placement in `deployment/physical-network.c4`.
3. **Validate & preview** with `npm run validate` and `npm run dev`.

## Updating & Deploying

1. Edit the relevant domain/workload/view `.c4` file under `model/`, `workloads/`, `deployment/`, or `views/`.
2. Preview locally with `npm run dev`.
3. Run `npm run publish` (validates with `--max-warnings 0`, builds `dist/`, pulls `secret/homelab/garage-docs` from Vault via `vault-operator`, and syncs to `s3://docs/` — **https://docs.lab.beavertech.xyz/** updates in ~1 second with zero GitOps churn).
4. Commit & push your `.c4` changes in `homelab_base`.
