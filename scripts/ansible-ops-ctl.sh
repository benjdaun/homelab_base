#!/usr/bin/env bash
set -euo pipefail

# Vault-backed short-lived/revocable become controller for the dedicated `ansible-ops` user.
# Never prints passwords, password hashes, or Vault tokens.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

VAULT_ADDR="${VAULT_ADDR:-https://vault.lab.beavertech.xyz}"
VAULT_K8S_NAMESPACE="${VAULT_K8S_NAMESPACE:-vault}"
VAULT_K8S_SA="${VAULT_K8S_SA:-vault-operator}"
VAULT_K8S_ROLE="${VAULT_K8S_ROLE:-homelab-operator}"

ANSIBLE_OPS_USER="ansible-ops"
ANSIBLE_OPS_SECRET_PATH="secret/data/ansible-ops/become"
ANSIBLE_OPS_METADATA_PATH="secret/metadata/ansible-ops/become"
ANSIBLE_OPS_POLICY="ansible-become-reader"
ANSIBLE_OPS_TOKEN_ROLE="ansible-ops"
ANSIBLE_OPS_MAX_TTL="8h"

SSH_KEY_PATH="${ANSIBLE_OPS_SSH_KEY_PATH:-${HOME}/.ssh/ansible-ops_ed25519}"
CONFIG_DIR="${ANSIBLE_OPS_CONFIG_DIR:-${HOME}/.config/homelab}"
TOKEN_FILE="${ANSIBLE_OPS_TOKEN_FILE:-${CONFIG_DIR}/ansible-ops-token}"
ACCESSORS_FILE="${CONFIG_DIR}/ansible-ops-token.accessors"

TMP_WORK_DIR=""
cleanup() {
  if [[ -n "${TMP_WORK_DIR}" && -d "${TMP_WORK_DIR}" ]]; then
    find "${TMP_WORK_DIR}" -type f -exec sh -c 'for f do : > "$f"; rm -f "$f"; done' _ {} + 2>/dev/null || true
    rm -rf "${TMP_WORK_DIR}" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

usage() {
  cat <<'EOF'
Usage: scripts/ansible-ops-ctl.sh <command> [options]

Commands:
  bootstrap [--force]     Idempotently generate ~/.ssh/ansible-ops_ed25519 (if missing),
                          configure Vault policy/token-role, and create secret/ansible-ops/become
                          (without overwriting an existing secret unless --force is passed).
  enable [--ttl 2h]       Mint a short-lived, orphan, non-renewable Vault sprint token
                          (policy: ansible-become-reader, max TTL: 8h) cached at
                          ~/.config/homelab/ansible-ops-token (mode 0600).
  disable                 Immediately revoke active sprint token(s) in Vault and delete
                          the local token file (instant kill switch, zero SSH calls).
  status                  Show whether autonomous become is ENABLED or DISABLED and remaining TTL.
  rotate                  Generate a new sudo password + SHA-512 hash, apply it to all 3 nodes
                          via ansible/run-ansible-ops.sh, then commit the new secret to Vault.
  with-hash -- <cmd...>   Run <cmd...> with ANSIBLE_OPS_PASSWORD_HASH injected transiently from
                          Vault (requires active sprint token; never prints the hash).
EOF
}

require_tools() {
  local missing=()
  for bin in curl jq kubectl openssl python3 ssh-keygen; do
    if ! command -v "${bin}" >/dev/null 2>&1; then
      missing+=("${bin}")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    echo "error: missing required tools: ${missing[*]}" >&2
    exit 1
  fi
}

vault_operator_login() {
  local k8s_jwt login_resp token
  k8s_jwt="$(kubectl -n "${VAULT_K8S_NAMESPACE}" create token "${VAULT_K8S_SA}" --duration=10m)"
  login_resp="$(curl -fsS -X POST "${VAULT_ADDR}/v1/auth/kubernetes/login" \
    -H "Content-Type: application/json" \
    --data-binary "$(jq -nc --arg jwt "${k8s_jwt}" --arg role "${VAULT_K8S_ROLE}" '{jwt:$jwt,role:$role}')")"
  token="$(printf '%s' "${login_resp}" | jq -r '.auth.client_token // empty')"
  if [[ -z "${token}" ]]; then
    echo "error: failed to obtain Vault token for role '${VAULT_K8S_ROLE}'" >&2
    exit 1
  fi
  printf '%s' "${token}"
}

ensure_vault_policies_and_role() {
  local op_token="$1"

  # 1. Additive update to homelab-operator: write-only on secret/data/ansible-ops/become (NO read!),
  #    metadata read-only, and scoped token-role management for short-lived sprint tokens.
  local homelab_op_policy
  homelab_op_policy="$(cat <<'HCL'
path "secret/data/homelab/*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list"]
}
path "secret/metadata/homelab/*" {
  capabilities = ["list", "read", "delete"]
}
path "sys/auth" {
  capabilities = ["read"]
}
path "sys/auth/oidc" {
  capabilities = ["create", "read", "update", "delete", "sudo"]
}
path "auth/oidc/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "sys/policies/acl/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
# Write-only management of ansible-ops sudo credential (EXPLICITLY NO read capability)
path "secret/data/ansible-ops/become" {
  capabilities = ["create", "update"]
}
# Metadata read-only (version/timestamps only; never returns secret values)
path "secret/metadata/ansible-ops/become" {
  capabilities = ["read"]
}
# Manage scoped token role and mint/inspect/revoke short-lived ansible-become-reader sprint tokens
path "auth/token/roles/ansible-ops" {
  capabilities = ["create", "read", "update"]
}
path "auth/token/create/ansible-ops" {
  capabilities = ["create", "update"]
}
path "auth/token/lookup-accessor" {
  capabilities = ["update"]
}
path "auth/token/revoke-accessor" {
  capabilities = ["update"]
}
HCL
)"

  jq -nc --arg policy "${homelab_op_policy}" '{policy:$policy}' \
    | curl -fsS -X PUT "${VAULT_ADDR}/v1/sys/policies/acl/homelab-operator" \
        -H "X-Vault-Token: ${op_token}" \
        -H "Content-Type: application/json" \
        --data-binary @- >/dev/null

  # 2. Dedicated read-only policy for ansible-ops sudo credential
  local reader_policy
  reader_policy="$(cat <<'HCL'
# Managed by scripts/ansible-ops-ctl.sh
# Read-only access to the dedicated ansible-ops sudo credential outside secret/homelab/*
path "secret/data/ansible-ops/become" {
  capabilities = ["read"]
}
path "secret/metadata/ansible-ops/become" {
  capabilities = ["read"]
}
HCL
)"

  jq -nc --arg policy "${reader_policy}" '{policy:$policy}' \
    | curl -fsS -X PUT "${VAULT_ADDR}/v1/sys/policies/acl/${ANSIBLE_OPS_POLICY}" \
        -H "X-Vault-Token: ${op_token}" \
        -H "Content-Type: application/json" \
        --data-binary @- >/dev/null

  # 3. Scoped orphan, non-renewable, max-TTL token role restricted solely to ansible-become-reader
  jq -nc \
    --arg policy "${ANSIBLE_OPS_POLICY}" \
    --arg max_ttl "${ANSIBLE_OPS_MAX_TTL}" \
    '{
      allowed_policies: [$policy],
      orphan: true,
      renewable: false,
      token_explicit_max_ttl: $max_ttl,
      token_period: 0
    }' \
    | curl -fsS -X POST "${VAULT_ADDR}/v1/auth/token/roles/${ANSIBLE_OPS_TOKEN_ROLE}" \
        -H "X-Vault-Token: ${op_token}" \
        -H "Content-Type: application/json" \
        --data-binary @- >/dev/null
}

generate_secret_payload_file() {
  local out_file="$1"
  python3 - "${ANSIBLE_OPS_USER}" "${out_file}" <<'PY'
import json, os, secrets, string, subprocess, sys

username, out_path = sys.argv[1], sys.argv[2]
alphabet = string.ascii_letters + string.digits + "._+-"
password = "".join(secrets.choice(alphabet) for _ in range(36))

proc = subprocess.run(
    ["openssl", "passwd", "-6", "-stdin"],
    input=(password + "\n").encode("utf-8"),
    capture_output=True,
    check=True,
)
password_sha512 = proc.stdout.decode("utf-8").strip()
if not password_sha512.startswith("$6$"):
    raise SystemExit("error: unexpected hash format from openssl passwd -6")

payload = {
    "data": {
        "username": username,
        "password": password,
        "password_sha512": password_sha512,
    }
}
fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(payload, f)
PY
}

revoke_tracked_tokens() {
  local op_token="${1:-}"
  local revoked_count=0

  # Revoke active local token via revoke-self first (does not even require K8s API if token is valid)
  if [[ -f "${TOKEN_FILE}" ]]; then
    local local_tok
    local_tok="$(tr -d '[:space:]' < "${TOKEN_FILE}")"
    if [[ -n "${local_tok}" ]]; then
      if curl -fsS -X POST "${VAULT_ADDR}/v1/auth/token/revoke-self" \
        -H "X-Vault-Token: ${local_tok}" >/dev/null 2>&1; then
        revoked_count=$((revoked_count + 1))
      fi
    fi
    : > "${TOKEN_FILE}" 2>/dev/null || true
    rm -f "${TOKEN_FILE}"
  fi

  # Also revoke any tracked accessors via homelab-operator
  if [[ -f "${ACCESSORS_FILE}" ]]; then
    if [[ -z "${op_token}" ]]; then
      op_token="$(vault_operator_login)"
    fi
    while IFS= read -r acc; do
      acc="$(printf '%s' "${acc}" | tr -d '[:space:]')"
      [[ -z "${acc}" ]] && continue
      if jq -nc --arg accessor "${acc}" '{accessor:$accessor}' \
        | curl -fsS -X POST "${VAULT_ADDR}/v1/auth/token/revoke-accessor" \
            -H "X-Vault-Token: ${op_token}" \
            -H "Content-Type: application/json" \
            --data-binary @- >/dev/null 2>&1; then
        revoked_count=$((revoked_count + 1))
      fi
    done < "${ACCESSORS_FILE}"
    : > "${ACCESSORS_FILE}" 2>/dev/null || true
    rm -f "${ACCESSORS_FILE}"
  fi

  printf '%d' "${revoked_count}"
}

cmd_bootstrap() {
  local force="false"
  while (( $# > 0 )); do
    case "$1" in
      --force) force="true"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) echo "error: unknown bootstrap option '$1'" >&2; exit 1 ;;
    esac
  done

  require_tools

  # 1. Local Ed25519 SSH keypair (idempotent; never committed)
  mkdir -p "${HOME}/.ssh"
  chmod 0700 "${HOME}/.ssh"
  if [[ -f "${SSH_KEY_PATH}" && -f "${SSH_KEY_PATH}.pub" ]]; then
    echo "SSH key already exists: ${SSH_KEY_PATH} (keeping existing key)"
  else
    ssh-keygen -t ed25519 -N "" -C "ansible-ops@homelab-command-center" -f "${SSH_KEY_PATH}" >/dev/null
    chmod 0600 "${SSH_KEY_PATH}"
    chmod 0644 "${SSH_KEY_PATH}.pub"
    echo "Generated Ed25519 keypair: ${SSH_KEY_PATH}"
  fi

  # 2. Vault policies & token role
  local op_token
  op_token="$(vault_operator_login)"
  ensure_vault_policies_and_role "${op_token}"
  echo "Configured Vault policy '${ANSIBLE_OPS_POLICY}' and token role '${ANSIBLE_OPS_TOKEN_ROLE}' (max TTL ${ANSIBLE_OPS_MAX_TTL})"

  # 3. Verify homelab-operator CANNOT read secret/data/ansible-ops/become directly
  local probe_code
  probe_code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "X-Vault-Token: ${op_token}" \
    "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}")"
  if [[ "${probe_code}" != "403" ]]; then
    echo "error: expected HTTP 403 when reading ${ANSIBLE_OPS_SECRET_PATH} with homelab-operator, got ${probe_code}" >&2
    exit 1
  fi
  echo "Verified kill-switch isolation: homelab-operator read of ${ANSIBLE_OPS_SECRET_PATH} -> HTTP 403"

  # 4. Write secret/ansible-ops/become (idempotent unless --force)
  local meta_resp meta_code current_ver
  TMP_WORK_DIR="$(mktemp -d)"
  chmod 0700 "${TMP_WORK_DIR}"
  meta_code="$(curl -sS -o "${TMP_WORK_DIR}/meta.json" -w '%{http_code}' \
    -H "X-Vault-Token: ${op_token}" \
    "${VAULT_ADDR}/v1/${ANSIBLE_OPS_METADATA_PATH}")"

  if [[ "${meta_code}" == "200" && "${force}" != "true" ]]; then
    current_ver="$(jq -r '.data.current_version // 0' "${TMP_WORK_DIR}/meta.json")"
    echo "Vault secret ${ANSIBLE_OPS_SECRET_PATH} already exists (version ${current_ver}); keeping intact (use --force to overwrite)"
  else
    generate_secret_payload_file "${TMP_WORK_DIR}/payload.json"
    local write_resp new_ver
    write_resp="$(curl -fsS -X POST "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}" \
      -H "X-Vault-Token: ${op_token}" \
      -H "Content-Type: application/json" \
      --data-binary "@${TMP_WORK_DIR}/payload.json")"
    new_ver="$(printf '%s' "${write_resp}" | jq -r '.data.version')"
    echo "Wrote Vault secret ${ANSIBLE_OPS_SECRET_PATH} (version ${new_ver}; keys: username, password, password_sha512)"
  fi

  echo "Bootstrap complete. Autonomous become remains DISABLED until you run:"
  echo "  ./scripts/ansible-ops-ctl.sh enable --ttl 2h"
}

cmd_enable() {
  local ttl="2h"
  while (( $# > 0 )); do
    case "$1" in
      --ttl)
        [[ $# -ge 2 ]] || { echo "error: --ttl requires a value (e.g. 30m, 2h)" >&2; exit 1; }
        ttl="$2"
        shift 2
        ;;
      --ttl=*)
        ttl="${1#*=}"
        shift
        ;;
      -h|--help) usage; exit 0 ;;
      *) echo "error: unknown enable option '$1'" >&2; exit 1 ;;
    esac
  done

  if [[ ! "${ttl}" =~ ^[0-9]+[smh]$ ]]; then
    echo "error: invalid --ttl '${ttl}' (expected format like 5m, 30m, 2h, max ${ANSIBLE_OPS_MAX_TTL})" >&2
    exit 1
  fi

  require_tools
  local op_token
  op_token="$(vault_operator_login)"

  # Cleanly revoke any prior active sprint token before minting a new one
  revoke_tracked_tokens "${op_token}" >/dev/null || true

  local mint_resp sprint_token accessor lease_duration
  mint_resp="$(jq -nc \
    --arg policy "${ANSIBLE_OPS_POLICY}" \
    --arg ttl "${ttl}" \
    '{policies:[$policy], ttl:$ttl, display_name:"ansible-ops-sprint"}' \
    | curl -fsS -X POST "${VAULT_ADDR}/v1/auth/token/create/${ANSIBLE_OPS_TOKEN_ROLE}" \
        -H "X-Vault-Token: ${op_token}" \
        -H "Content-Type: application/json" \
        --data-binary @-)"

  sprint_token="$(printf '%s' "${mint_resp}" | jq -r '.auth.client_token // empty')"
  accessor="$(printf '%s' "${mint_resp}" | jq -r '.auth.accessor // empty')"
  lease_duration="$(printf '%s' "${mint_resp}" | jq -r '.auth.lease_duration // 0')"

  if [[ -z "${sprint_token}" || -z "${accessor}" ]]; then
    echo "error: failed to mint sprint token from Vault role '${ANSIBLE_OPS_TOKEN_ROLE}'" >&2
    exit 1
  fi

  mkdir -p "${CONFIG_DIR}"
  chmod 0700 "${CONFIG_DIR}"

  local old_umask
  old_umask="$(umask)"
  umask 077
  printf '%s\n' "${sprint_token}" > "${TOKEN_FILE}"
  chmod 0600 "${TOKEN_FILE}"
  printf '%s\n' "${accessor}" >> "${ACCESSORS_FILE}"
  chmod 0600 "${ACCESSORS_FILE}"
  umask "${old_umask}"

  local lookup_resp expire_time
  lookup_resp="$(curl -fsS -H "X-Vault-Token: ${sprint_token}" "${VAULT_ADDR}/v1/auth/token/lookup-self")"
  expire_time="$(printf '%s' "${lookup_resp}" | jq -r '.data.expire_time // "unknown"')"

  echo "Autonomous become ENABLED"
  echo "  Token file: ${TOKEN_FILE} (mode 0600)"
  echo "  Policy:     ${ANSIBLE_OPS_POLICY} (orphan, non-renewable)"
  echo "  Accessor:   ${accessor}"
  echo "  TTL:        ${lease_duration}s (expires ${expire_time})"
}

cmd_disable() {
  require_tools
  revoke_tracked_tokens "" >/dev/null
  echo "Autonomous become DISABLED (revoked active sprint token(s) in Vault; removed ${TOKEN_FILE})"
}

format_duration() {
  local secs="$1"
  local h=$((secs / 3600))
  local m=$(((secs % 3600) / 60))
  local s=$((secs % 60))
  if (( h > 0 )); then
    printf '%dh%02dm%02ds' "${h}" "${m}" "${s}"
  elif (( m > 0 )); then
    printf '%dm%02ds' "${m}" "${s}"
  else
    printf '%ds' "${s}"
  fi
}

cmd_status() {
  require_tools
  if [[ ! -f "${TOKEN_FILE}" ]]; then
    echo "Status: DISABLED (no sprint token at ${TOKEN_FILE})"
    return 0
  fi

  local sprint_token
  sprint_token="$(tr -d '[:space:]' < "${TOKEN_FILE}")"
  if [[ -z "${sprint_token}" ]]; then
    echo "Status: DISABLED (empty token file at ${TOKEN_FILE})"
    return 0
  fi

  TMP_WORK_DIR="$(mktemp -d)"
  chmod 0700 "${TMP_WORK_DIR}"
  local http_code
  http_code="$(curl -sS -o "${TMP_WORK_DIR}/lookup.json" -w '%{http_code}' \
    -H "X-Vault-Token: ${sprint_token}" \
    "${VAULT_ADDR}/v1/auth/token/lookup-self")"

  if [[ "${http_code}" != "200" ]]; then
    echo "Status: DISABLED (local token rejected by Vault with HTTP ${http_code}; expired or revoked)"
    return 0
  fi

  local caps_resp can_read
  caps_resp="$(jq -nc --arg path "${ANSIBLE_OPS_SECRET_PATH}" '{paths:[$path]}' \
    | curl -fsS -X POST "${VAULT_ADDR}/v1/sys/capabilities-self" \
        -H "X-Vault-Token: ${sprint_token}" \
        -H "Content-Type: application/json" \
        --data-binary @-)"
  can_read="$(printf '%s' "${caps_resp}" | jq -r --arg path "${ANSIBLE_OPS_SECRET_PATH}" '(.data[$path] // []) | index("read") != null')"

  local ttl expire_time accessor policies
  ttl="$(jq -r '.data.ttl // 0' "${TMP_WORK_DIR}/lookup.json")"
  expire_time="$(jq -r '.data.expire_time // "unknown"' "${TMP_WORK_DIR}/lookup.json")"
  accessor="$(jq -r '.data.accessor // "unknown"' "${TMP_WORK_DIR}/lookup.json")"
  policies="$(jq -r '(.data.policies // []) | join(", ")' "${TMP_WORK_DIR}/lookup.json")"

  if [[ "${can_read}" != "true" || "${ttl}" -le 0 ]]; then
    echo "Status: DISABLED (token lacks read capability on ${ANSIBLE_OPS_SECRET_PATH} or TTL=0)"
    return 0
  fi

  echo "Status: ENABLED"
  echo "  Remaining TTL: $(format_duration "${ttl}") (${ttl}s)"
  echo "  Expires:       ${expire_time}"
  echo "  Policies:      ${policies}"
  echo "  Accessor:      ${accessor}"
}

cmd_with_hash() {
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  if (( $# == 0 )); then
    echo "error: usage: scripts/ansible-ops-ctl.sh with-hash -- <command...>" >&2
    exit 1
  fi
  require_tools

  if [[ ! -f "${TOKEN_FILE}" ]]; then
    echo "error: autonomous become is DISABLED (missing ${TOKEN_FILE}). Run './scripts/ansible-ops-ctl.sh enable --ttl 15m' first." >&2
    exit 1
  fi

  local sprint_token
  sprint_token="$(tr -d '[:space:]' < "${TOKEN_FILE}")"
  if [[ -z "${sprint_token}" ]]; then
    echo "error: sprint token file ${TOKEN_FILE} is empty." >&2
    exit 1
  fi

  TMP_WORK_DIR="$(mktemp -d)"
  chmod 0700 "${TMP_WORK_DIR}"
  local http_code
  http_code="$(curl -sS -o "${TMP_WORK_DIR}/secret.json" -w '%{http_code}' \
    -H "X-Vault-Token: ${sprint_token}" \
    "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}")"
  if [[ "${http_code}" != "200" ]]; then
    echo "error: Vault denied read of ${ANSIBLE_OPS_SECRET_PATH} (HTTP ${http_code}). Token may be expired or revoked." >&2
    exit 1
  fi

  local hash_val
  hash_val="$(jq -r '.data.data.password_sha512 // empty' "${TMP_WORK_DIR}/secret.json")"
  if [[ -z "${hash_val}" ]]; then
    echo "error: password_sha512 missing in Vault secret ${ANSIBLE_OPS_SECRET_PATH}" >&2
    exit 1
  fi

  local rc=0
  ANSIBLE_OPS_PASSWORD_HASH="${hash_val}" "$@" || rc=$?
  return "${rc}"
}

cmd_rotate() {
  require_tools

  # Require an active sprint token so we can authenticate sudo on all 3 nodes with the CURRENT password
  if [[ ! -f "${TOKEN_FILE}" ]]; then
    echo "error: autonomous become must be ENABLED before rotating (missing ${TOKEN_FILE})." >&2
    echo "Run './scripts/ansible-ops-ctl.sh enable --ttl 15m' first." >&2
    exit 1
  fi

  local sprint_token
  sprint_token="$(tr -d '[:space:]' < "${TOKEN_FILE}")"
  TMP_WORK_DIR="$(mktemp -d)"
  chmod 0700 "${TMP_WORK_DIR}"
  local check_code
  check_code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "X-Vault-Token: ${sprint_token}" \
    "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}")"
  if [[ "${check_code}" != "200" ]]; then
    echo "error: active sprint token cannot read ${ANSIBLE_OPS_SECRET_PATH} (HTTP ${check_code}). Re-run 'enable'." >&2
    exit 1
  fi

  # 1. Generate new random password + SHA-512 hash transiently in memory/0600 temp file
  generate_secret_payload_file "${TMP_WORK_DIR}/new-payload.json"
  local new_hash
  new_hash="$(jq -r '.data.password_sha512' "${TMP_WORK_DIR}/new-payload.json")"

  # 2. Apply NEW hash to all 3 nodes BEFORE updating Vault (sudo still authenticates with OLD Vault password!)
  echo "Applying rotated password hash to all 3 nodes via ansible/run-ansible-ops.sh..."
  ANSIBLE_OPS_PASSWORD_HASH="${new_hash}" \
    "${REPO_ROOT}/ansible/run-ansible-ops.sh" "${REPO_ROOT}/ansible/base.yml" --tags ansible-ops

  # 3. Only after all 3 nodes succeed, commit the new password + hash to Vault
  local op_token write_resp new_ver
  op_token="$(vault_operator_login)"
  write_resp="$(curl -fsS -X POST "${VAULT_ADDR}/v1/${ANSIBLE_OPS_SECRET_PATH}" \
    -H "X-Vault-Token: ${op_token}" \
    -H "Content-Type: application/json" \
    --data-binary "@${TMP_WORK_DIR}/new-payload.json")"
  new_ver="$(printf '%s' "${write_resp}" | jq -r '.data.version')"

  echo "Rotation complete: updated all 3 nodes and committed Vault secret ${ANSIBLE_OPS_SECRET_PATH} (version ${new_ver})."
}

main() {
  local cmd="${1:-}"
  case "${cmd}" in
    bootstrap) shift; cmd_bootstrap "$@" ;;
    enable)    shift; cmd_enable "$@" ;;
    disable)   shift; cmd_disable "$@" ;;
    status)    shift; cmd_status "$@" ;;
    rotate)    shift; cmd_rotate "$@" ;;
    with-hash) shift; cmd_with_hash "$@" ;;
    -h|--help|"") usage; exit 0 ;;
    *) echo "error: unknown command '${cmd}'" >&2; usage >&2; exit 1 ;;
  esac
}

main "$@"
