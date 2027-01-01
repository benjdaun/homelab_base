#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="${SCRIPT_DIR}/dist"

if [[ ! -f "${DIST_DIR}/index.html" ]]; then
  echo "error: missing LikeC4 build output at ${DIST_DIR}/index.html (run 'npm run build' first)" >&2
  exit 1
fi

S3_ENDPOINT="${GARAGE_S3_ENDPOINT:-https://s3.lab.beavertech.xyz}"
S3_REGION="${GARAGE_S3_REGION:-garage}"
S3_BUCKET="${GARAGE_DOCS_BUCKET:-docs}"

# Fetch docs-publisher credentials from Vault autonomously unless already provided via env (e.g. CI)
if [[ -z "${AWS_ACCESS_KEY_ID:-}" || -z "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
  K8S_JWT="$(kubectl -n vault create token vault-operator --duration=10m)"
  VAULT_TOKEN="$(curl -fsSL -X POST https://vault.lab.beavertech.xyz/v1/auth/kubernetes/login \
    -d "{\"jwt\":\"${K8S_JWT}\",\"role\":\"homelab-operator\"}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])")"

  CREDS_JSON="$(curl -fsSL -H "X-Vault-Token: ${VAULT_TOKEN}" \
    https://vault.lab.beavertech.xyz/v1/secret/data/homelab/garage-docs)"

  AWS_ACCESS_KEY_ID="$(printf '%s' "${CREDS_JSON}" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['data']['access-key-id'])")"
  AWS_SECRET_ACCESS_KEY="$(printf '%s' "${CREDS_JSON}" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['data']['secret-access-key'])")"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
fi

export AWS_DEFAULT_REGION="${S3_REGION}"
export AWS_EC2_METADATA_DISABLED=true
# AWS CLI v2.23+ defaults to CRC32 streaming checksums that non-AWS S3 endpoints may reject
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required

echo "Syncing ${DIST_DIR} -> s3://${S3_BUCKET}/ (${S3_ENDPOINT})..."

# Pass 1: upload content-hashed assets first with long immutable caching (no --delete yet for atomic cutover)
if [[ -d "${DIST_DIR}/assets" ]]; then
  aws s3 sync "${DIST_DIR}/assets/" "s3://${S3_BUCKET}/assets/" \
    --endpoint-url "${S3_ENDPOINT}" \
    --region "${S3_REGION}" \
    --cache-control "public, max-age=31536000, immutable" \
    --no-progress
fi

# Pass 2: upload index.html and root files with no-cache (preserve standalone /tour/ site)
aws s3 sync "${DIST_DIR}/" "s3://${S3_BUCKET}/" \
  --endpoint-url "${S3_ENDPOINT}" \
  --region "${S3_REGION}" \
  --exclude "assets/*" \
  --exclude "tour/*" \
  --exclude "likec4-views.js" \
  --cache-control "no-cache" \
  --delete \
  --no-progress

# Pass 3: prune obsolete hashed assets after index.html points to the new ones
if [[ -d "${DIST_DIR}/assets" ]]; then
  aws s3 sync "${DIST_DIR}/assets/" "s3://${S3_BUCKET}/assets/" \
    --endpoint-url "${S3_ENDPOINT}" \
    --region "${S3_REGION}" \
    --cache-control "public, max-age=31536000, immutable" \
    --delete \
    --no-progress
fi

echo "Published LikeC4 architecture portal to https://docs.lab.beavertech.xyz/"
