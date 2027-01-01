#!/usr/bin/env python3
"""Lint LikeC4 exports/model.json for quality regressions and homelab inventory drift."""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

BASE_DIR = Path(os.environ.get("HOMELAB_BASE_DIR", Path(__file__).resolve().parents[4]))
GITOPS_DIR = Path(os.environ.get("HOMELAB_GITOPS_DIR", "/Users/benjdaun/workspace/homelab-gitops"))
MODEL_JSON = BASE_DIR / "docs/architecture/exports/model.json"
INVENTORY_INI = BASE_DIR / "ansible/inventory/prod-hosts.ini"
APPS_DIR = GITOPS_DIR / "applications"


def main() -> int:
    if not MODEL_JSON.is_file():
        print(f"ERROR: missing {MODEL_JSON} (run 'npm run export:all' first)", file=sys.stderr)
        return 1

    data = json.loads(MODEL_JSON.read_text(encoding="utf-8"))
    views = data.get("views", {})
    view_ids = set(views.keys())
    errors: list[str] = []

    # 1. Fail on rolled-up [...] edge labels (LikeC4 default when multi-edges aggregate without a title)
    for vid, view in views.items():
        for edge in view.get("edges", []):
            if edge.get("label") == "[...]":
                errors.append(
                    f"View '{vid}' has rolled-up '[...]' edge: {edge.get('source')} -> {edge.get('target')}"
                )
        for node in view.get("nodes", []):
            nav = node.get("navigateTo")
            if nav and nav not in view_ids:
                errors.append(
                    f"View '{vid}' node '{node.get('id')}' has broken navigateTo '{nav}'"
                )

    # 2. Informational drift check against physical inventory & Argo CD applications
    model_blob = MODEL_JSON.read_text(encoding="utf-8").lower()
    missing_nodes: list[str] = []
    if INVENTORY_INI.is_file():
        for line in INVENTORY_INI.read_text(encoding="utf-8").splitlines():
            m = re.search(r"node_name=(\S+)", line)
            if m and m.group(1).lower() not in model_blob:
                missing_nodes.append(m.group(1))

    # Map Argo CD app filenames to canonical keywords in the model (skip helper/config/CRD split apps)
    ignore_suffixes = ("-config", "-crds", "-tls")
    ignore_apps = {"lan-ui"}
    unmentioned_apps: list[str] = []
    if APPS_DIR.is_dir():
        for app_file in sorted(APPS_DIR.glob("*.yaml")):
            name = app_file.stem
            if name in ignore_apps or name.endswith(ignore_suffixes):
                continue
            tokens = [t for t in re.split(r"[-_]", name.lower()) if len(t) > 2]
            if tokens and not any(tok in model_blob for tok in tokens):
                unmentioned_apps.append(name)

    print(
        f"LikeC4 lint: {len(data.get('elements', {}))} elements, "
        f"{len(data.get('relations', {}))} relations, {len(views)} views"
    )

    if missing_nodes:
        print(f"WARN: inventory nodes not found in model: {', '.join(missing_nodes)}")
    if unmentioned_apps:
        print(f"INFO: Argo CD apps not explicitly matched in model: {', '.join(unmentioned_apps)}")

    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print("OK: 0 rolled-up '[...]' edges, 0 broken navigateTo links")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
