# Homelab Guided Tour (`https://docs.lab.beavertech.xyz/tour/`)

Self-contained, zero-CDN static technical guide and hands-on walkthrough for the **3-node HA K3s Homelab Private Development Platform** and **Phase B ISA-95 Industrial Automation Lab**.

Hosted alongside (but cleanly separated from) the LikeC4 interactive architecture portal (`/` -> `docs/architecture/`) inside the Garage S3 `docs` bucket behind Pocket ID SSO (`oauth2-proxy`).

## Files

| File | Purpose |
| --- | --- |
| `index.html` | Full 8-section Guided Tour, service directory cards, VIP/storage/backup tables, and hands-on runbooks |
| `styles.css` | Offline-ready responsive layout, dark/light themes, sticky sidebar TOC, search highlighting, and print styles |
| `app.js` | Dark/light theme toggle, `/` & `⌘K` search/filter across services & commands, `IntersectionObserver` TOC spy, and one-click copy buttons |
| `publish.sh` | Vault `vault-operator` K8s auth + Garage S3 sync (`docs/tour/` -> `s3://docs/tour/`, excluding `publish.sh` & `README.md`) |

## Local Preview

Open directly or serve locally with Python:

```bash
python3 -m http.server 8088 --directory docs/tour
# Browse to http://127.0.0.1:8088/
```

## Publishing

```bash
./docs/tour/publish.sh
```

`publish.sh` pulls `secret/homelab/garage-docs` autonomously from Vault via `ServiceAccount/vault-operator` (`role: homelab-operator`) and syncs static assets to `s3://docs/tour/` at `https://s3.lab.beavertech.xyz`. Re-publishing LikeC4 diagrams via `docs/architecture/publish.sh` preserves `s3://docs/tour/*` (`--exclude "tour/*"`).
