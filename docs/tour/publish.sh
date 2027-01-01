#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ ! -f "${SCRIPT_DIR}/index.html" ]]; then
  echo "error: missing guided tour entrypoint at ${SCRIPT_DIR}/index.html" >&2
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

echo "Syncing ${SCRIPT_DIR}/ -> s3://${S3_BUCKET}/tour/ (${S3_ENDPOINT})..."

aws s3 sync "${SCRIPT_DIR}/" "s3://${S3_BUCKET}/tour/" \
  --endpoint-url "${S3_ENDPOINT}" \
  --region "${S3_REGION}" \
  --exclude "publish.sh" \
  --exclude "README.md" \
  --exclude ".DS_Store" \
  --cache-control "no-cache" \
  --delete \
  --no-progress

echo "Published Homelab Guided Tour to https://docs.lab.beavertech.xyz/tour/"
