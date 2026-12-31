#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITOPS_DOCS_DIR="${1:-/Users/benjdaun/workspace/homelab-gitops/platform/docs}"

LIKEC4_DIST="${SCRIPT_DIR}/dist"
BUNDLES_DIR="${GITOPS_DOCS_DIR}/bundles"

if [[ ! -f "${LIKEC4_DIST}/index.html" ]]; then
  echo "error: missing LikeC4 build output at ${LIKEC4_DIST}/index.html (run 'npm run build' first)" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

mkdir -p "${BUNDLES_DIR}"
rm -f "${BUNDLES_DIR}"/likec4-part-*.yaml "${BUNDLES_DIR}/d2.yaml" "${BUNDLES_DIR}/kustomization.yaml"

# Package LikeC4 dist cleanly without macOS AppleDouble ._ metadata files.
COPYFILE_DISABLE=1 tar --exclude='likec4-views.js' --exclude='._*' -czf "${TMP_DIR}/likec4.tar.gz" -C "${LIKEC4_DIST}" .

# Split tarball into <=450KB raw chunks (~600KB base64) so every ConfigMap stays well under etcd's 1 MiB limit.
split -b 460800 -a 2 "${TMP_DIR}/likec4.tar.gz" "${TMP_DIR}/likec4-part-"

BUNDLE_RESOURCES=()
PROJECTED_SOURCES=""

for part in "${TMP_DIR}"/likec4-part-*; do
  idx="${part##*-}"
  cm_name="docs-likec4-part-${idx}"
  out_file="${BUNDLES_DIR}/likec4-part-${idx}.yaml"
  b64="$(base64 < "${part}" | tr -d '\n')"
  cat > "${out_file}" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${cm_name}
  namespace: docs
binaryData:
  part-${idx}: ${b64}
EOF
  BUNDLE_RESOURCES+=("likec4-part-${idx}.yaml")
  PROJECTED_SOURCES="${PROJECTED_SOURCES}
            - configMap:
                name: ${cm_name}"
done

{
  echo "apiVersion: kustomize.config.k8s.io/v1beta1"
  echo "kind: Kustomization"
  echo "resources:"
  for res in "${BUNDLE_RESOURCES[@]}"; do
    echo "  - ${res}"
  done
} > "${BUNDLES_DIR}/kustomization.yaml"

BUNDLE_HASH="$(shasum -a 256 "${TMP_DIR}/likec4.tar.gz" | awk '{print $1}')"

cat > "${GITOPS_DOCS_DIR}/nginx-config.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: docs-site-config
  namespace: docs
data:
  default.conf: |
    server {
        listen 8080;
        server_name _;
        root /usr/share/nginx/html;
        index index.html;
        absolute_redirect off;

        gzip on;
        gzip_min_length 1024;
        gzip_types text/plain text/css application/javascript application/json image/svg+xml;

        location = /healthz {
            access_log off;
            add_header Content-Type text/plain;
            return 200 "ok\n";
        }

        location ^~ /likec4 {
            return 301 /;
        }

        location /assets/ {
            expires 7d;
            add_header Cache-Control "public, immutable";
        }

        location / {
            try_files $uri $uri/ /index.html;
        }
    }
EOF

cat > "${GITOPS_DOCS_DIR}/deployment.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: homelab-docs
  namespace: docs
  labels:
    app.kubernetes.io/name: homelab-docs
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: homelab-docs
  template:
    metadata:
      labels:
        app.kubernetes.io/name: homelab-docs
      annotations:
        docs.lab.beavertech.xyz/bundle-sha256: "${BUNDLE_HASH}"
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        - name: unpack-docs
          image: nginxinc/nginx-unprivileged:1.27-alpine
          command:
            - /bin/sh
            - -ec
            - |
              cat /bundles/likec4/part-* | tar -xzf - -C /site
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: site
              mountPath: /site
            - name: likec4-bundles
              mountPath: /bundles/likec4
              readOnly: true
      containers:
        - name: nginx
          image: nginxinc/nginx-unprivileged:1.27-alpine
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
          readinessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 2
            periodSeconds: 10
          livenessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 5
            periodSeconds: 20
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: site
              mountPath: /usr/share/nginx/html
              readOnly: true
            - name: site-config
              mountPath: /etc/nginx/conf.d/default.conf
              subPath: default.conf
              readOnly: true
      volumes:
        - name: site
          emptyDir: {}
        - name: site-config
          configMap:
            name: docs-site-config
        - name: likec4-bundles
          projected:
            sources:${PROJECTED_SOURCES}
EOF

echo "Published LikeC4 portal to ${GITOPS_DOCS_DIR}"
echo "  ConfigMap chunks: ${#BUNDLE_RESOURCES[@]}"
echo "  Bundle sha256:    ${BUNDLE_HASH}"
