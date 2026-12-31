# Homelab Architecture Portal (LikeC4)

Interactive C4 architecture-as-code documentation for the **3-node HA K3s Private Development Platform** (`v1.37.4+k3s1`), built with [LikeC4](https://likec4.dev/) and served at **https://docs.lab.beavertech.xyz/** (protected by Pocket ID SSO via `oauth2-proxy`).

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
| `npm run publish` | Validate, build, and package `dist/` into `homelab-gitops/platform/docs/` for Argo CD deployment |

## Source Layout

- `likec4.config.json` — Project metadata (`homelab-platform`) and default styling/exclusions
- `spec.c4` — Semantic element kinds, deployment node kinds, typed relationships, color tokens, and tags
- `model.c4` — Logical C4 model: operator, Command Center Mac, external perimeter (GitHub, Cloudflare DNS, Let's Encrypt), and all homelab platform subsystems & workloads
- `deployment.c4` — Physical 3-node hardware & dual-network topology (`192.168.0.0/24` Wi-Fi LAN + VIPs vs `10.10.0.0/24` dedicated Ethernet switch mesh)
- `views.c4` — Layered static & deployment views with `navigateTo` drill-downs
- `flows.c4` — Interactive dynamic UML sequence views (`variant sequence`)
- `exports/` — Generated Mermaid, Graphviz DOT, DrawIO, and JSON model exports
- `publish-to-gitops.sh` — Packages `dist/` into chunked ConfigMaps under `homelab-gitops/platform/docs/` and updates the rollout hash

## Views Implemented

| View ID | Title | Type | Purpose |
| --- | --- | --- | --- |
| `index` | 01 — Homelab Platform Landscape | Element (C4 L1–2) | Top-level overview of operator, external services, and homelab subsystems with click-through drill-downs |
| `platform-containers` | 02 — Core Platform Services (C4 L2) | Element (C4 L2) | Argo CD, MetalLB, Traefik, cert-manager, trust-manager, Pocket ID v3, Crunchy Postgres HA, oauth2-proxy, Vault, ESO, Longhorn, Telemetry, and workload drill-downs |
| `physical-network` | 03 — Physical Hardware & Dual-Network Topology | Deployment | 3 Pop!_OS nodes (`beelink-amd`, `beelink-intel`, `dell`), Wi-Fi `192.168.0.0/24` vs Switch `10.10.0.0/24`, Keepalived VIP `.239`, MetalLB `.240–.250`, K3s embedded etcd, Flannel, Longhorn, Vega 8 GPU, local registry |
| `ingress-sso-flow` | 04 — Ingress, TLS & SSO Authentication Flow | Dynamic (Sequence) | DNS + TLS ingress plus `alt` branches for Native OIDC (Argo CD / Vault) and ForwardAuth SSO (`oauth2-proxy` -> Longhorn / Docs) |
| `secrets-kafka-pki` | 05 — Secrets, Vault PKI & Kafka mTLS Rotation | Element | Vault PKI mounts (`pki-cluster-v1`, `pki-cluster-v2`, `pki-clients`), ESO, cert-manager, Strimzi 1.4.0, Kafka 4.4.0 KRaft, trust-manager (`orders-trust`), `KafkaTrustRollout`, and mTLS clients |
| `kafka-ca-rotation-flow` | 05b — Kafka Zero-Downtime CA Rotation Flow | Dynamic (Sequence) | Phased dual-CA truststore propagation, `pki-cluster-v2` signing, rolling broker reload, and CA retirement |
| `inference-observability` | 06 — AI Inference Failover & Observability | Element | `InferenceFailover` CRD/controller, Gateway, primary Mac host (`mac-host.homelab.local:8080`), standby Vulkan `llama.cpp` on `beelink-amd` Vega 8, Prometheus, AMD GPU Exporter, and 4 Grafana dashboards |
| `inference-failover-flow` | 06b — AI Inference Automatic Failover Flow | Dynamic (Sequence) | Continuous health probing, automatic primary -> standby failover, and Prometheus/Grafana telemetry |

## Updating & Deploying

1. Edit `model.c4`, `deployment.c4`, `views.c4`, or `flows.c4`.
2. Preview locally with `npm run dev`.
3. Run `npm run publish` (validates, builds `dist/`, and updates `homelab-gitops/platform/docs/`).
4. Commit & push both `homelab_base` and `homelab-gitops`; Argo CD automatically rolls `https://docs.lab.beavertech.xyz/`.
