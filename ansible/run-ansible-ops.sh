#!/usr/bin/env bash
set -euo pipefail

# Wrapper for running Ansible autonomously as `ansible-ops` using a short-lived,
# revocable Vault sprint token. Fails closed whenever autonomous become is disabled
# or the sprint token has expired/been revoked. Never prints or logs secrets.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

VAULT_ADDR="${VAULT_ADDR:-https://vault.lab.beavertech.xyz}"
ANSIBLE_OPS_SECRET_PATH="secret/data/ansible-ops/become"
TOKEN_FILE="${ANSIBLE_OPS_TOKEN_FILE:-${HOME}/.config/homelab/ansible-ops-token}"
INVENTORY_FILE="${ANSIBLE_OPS_INVENTORY:-${REPO_ROOT}/ansible/inventory/ansible-ops-hosts.ini}"

if (( $# == 0 )) || [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'EOF'
Usage: ansible/run-ansible-ops.sh <playbook.yml> [ansible-playbook args...]

Example:
  ./scripts/ansible-ops-ctl.sh enable --ttl 2h
  ./ansible/run-ansible-ops.sh ansible/base.yml --check --diff
  ./ansible/run-ansible-ops.sh ansible/base.yml
  ./scripts/ansible-ops-ctl.sh disable
EOF
  exit 0
fi

for bin in curl jq ansible-playbook; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    echo "error: missing required tool '${bin}'" >&2
    exit 1
  fi
done

if [[ ! -f "${INVENTORY_FILE}" ]]; then
  echo "error: inventory file not found: ${INVENTORY_FILE}" >&2
  exit 1
fi

if [[ ! -f "${TOKEN_FILE}" ]]; then
  echo "error: autonomous become is DISABLED (missing ${TOKEN_FILE})." >&2
  echo "Enable a short-lived sprint window first: ./scripts/ansible-ops-ctl.sh enable --ttl 2h" >&2
  exit 1
fi

SPRINT_TOKEN="$(tr -d '[:space:]' < "${TOKEN_FILE}")"
if [[ -z "${SPRINT_TOKEN}" ]]; then
  echo "error: sprint token file ${TOKEN_FILE} is empty; autonomous become is DISABLED." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
chmod 0700 "${TMP_DIR}"
cleanup() {
  if [[ -d "${TMP_DIR}" ]]; then
    find "${TMP_DIR}" -type f -exec sh -c 'for f do : > "$f"; rm -f "$f"; done' _ {} + 2>/dev/null || true
    rm -rf "${TMP_DIR}" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

HTTP_CODE="$(curl -sS -o "${TMP_DIR}/secret.json" -w '%{http_code}' \
  -H "X-Vault-Token: ${SPRINT_TOKEN}" \
  "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}")"

if [[ "${HTTP_CODE}" != "200" ]]; then
  echo "error: Vault denied access to ${ANSIBLE_OPS_SECRET_PATH} (HTTP ${HTTP_CODE})." >&2
  echo "Autonomous become is disabled, revoked, or expired. Re-enable with: ./scripts/ansible-ops-ctl.sh enable --ttl 2h" >&2
  exit 1
fi

BECOME_VARS_FILE="${TMP_DIR}/become-vars.json"
OLD_UMASK="$(umask)"
umask 077
jq -c '{ansible_become_password: (.data.data.password // error("missing password"))}' \
  "${TMP_DIR}/secret.json" > "${BECOME_VARS_FILE}"
chmod 0600 "${BECOME_VARS_FILE}"
umask "${OLD_UMASK}"

# Preserve caller-supplied ANSIBLE_OPS_PASSWORD_HASH (used during password rotation);
# otherwise supply the current Vault hash so full base.yml runs succeed idempotently.
if [[ -z "${ANSIBLE_OPS_PASSWORD_HASH:-}" ]]; then
  ANSIBLE_OPS_PASSWORD_HASH="$(jq -r '.data.data.password_sha512 // empty' "${TMP_DIR}/secret.json")"
  export ANSIBLE_OPS_PASSWORD_HASH
fi

# Wipe raw Vault response immediately before launching Ansible
: > "${TMP_DIR}/secret.json"
rm -f "${TMP_DIR}/secret.json"

RC=0
ansible-playbook -i "${INVENTORY_FILE}" -e "@${BECOME_VARS_FILE}" "$@" || RC=$?
exit "${RC}"
