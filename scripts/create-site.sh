#!/usr/bin/env bash
# =============================================================================
# create-site.sh — Provision a new tenant site on the ERPNext bench
#
# Each tenant gets an isolated Frappe site with its own MariaDB database.
# Frappe routes requests to the correct site via the HTTP Host header.
# All tenants in a bench share workers, Redis, and the MariaDB server
# (but NOT databases — each site has its own).
#
# Usage:
#   bash scripts/create-site.sh <site-fqdn> [app1,app2,...]
#
# Examples:
#   bash scripts/create-site.sh farmcorp.neuroagro.ai
#   bash scripts/create-site.sh acme.neuroagro.ai erpnext,agriculture
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <site-fqdn> [apps-csv]"
  echo "Example: $0 farmcorp.neuroagro.ai erpnext,agriculture"
  exit 1
fi

# Load .env
if [[ ! -f "${ROOT_DIR}/.env" ]]; then
  echo "ERROR: ${ROOT_DIR}/.env not found."
  exit 1
fi
# shellcheck source=/dev/null
source "${ROOT_DIR}/.env"

: "${GCP_PROJECT_ID:?GCP_PROJECT_ID must be set}"
: "${GCP_ZONE:?GCP_ZONE must be set}"
: "${INSTANCE_NAME:?INSTANCE_NAME must be set}"
: "${DB_PASSWORD:?DB_PASSWORD must be set}"
: "${ADMIN_PASSWORD:?ADMIN_PASSWORD must be set}"
: "${STATIC_IP_NAME:?STATIC_IP_NAME must be set}"
: "${GCP_REGION:?GCP_REGION must be set}"

SITE_NAME="$1"
APPS_CSV="${2:-erpnext,agriculture}"
GITOPS_DIR="/opt/gitops"
REPO_DIR="/opt/frappe_docker"
DNS_ZONE_NAME="neuroagro-ai"

# Validate FQDN
if [[ ! "${SITE_NAME}" =~ \. ]]; then
  echo "ERROR: site name must be a fully qualified domain (e.g., tenant.neuroagro.ai)"
  exit 1
fi

remote() {
  gcloud compute ssh "${INSTANCE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}" \
    --command="$*"
}

echo "============================================================"
echo "  NeuroAgro ERP — Provisioning New Tenant"
echo "  Site: ${SITE_NAME}"
echo "  Apps: ${APPS_CSV}"
echo "============================================================"
echo ""

# ─── Step 1: Create DNS A record ──────────────────────────────────────────────
echo ">>> [1/4] Creating DNS A record for ${SITE_NAME}..."
STATIC_IP=$(gcloud compute addresses describe "${STATIC_IP_NAME}" \
  --region="${GCP_REGION}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(address)")

SITE_FQDN="${SITE_NAME}."
if gcloud dns record-sets describe "${SITE_FQDN}" \
   --project="${GCP_PROJECT_ID}" \
   --zone="${DNS_ZONE_NAME}" \
   --type=A &>/dev/null; then
  echo "    DNS A record already exists for ${SITE_NAME}."
else
  gcloud dns record-sets create "${SITE_FQDN}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${DNS_ZONE_NAME}" \
    --type=A \
    --ttl=300 \
    --rrdatas="${STATIC_IP}"
  echo "    Created: ${SITE_NAME} → ${STATIC_IP}"
fi

# ─── Step 2: Update SITES_RULE in erpnext-one.env ─────────────────────────────
echo ">>> [2/4] Updating Traefik routing rule..."
CURRENT_RULE=$(remote "grep '^SITES_RULE=' ${GITOPS_DIR}/erpnext-one.env | cut -d= -f2-" 2>/dev/null || echo "")

if echo "${CURRENT_RULE}" | grep -q "${SITE_NAME}"; then
  echo "    ${SITE_NAME} already in routing rule, skipping update."
else
  if [[ -z "${CURRENT_RULE}" ]]; then
    NEW_RULE="Host(\`${SITE_NAME}\`)"
  else
    NEW_RULE="${CURRENT_RULE} || Host(\`${SITE_NAME}\`)"
  fi

  # Update env file on VM
  remote "
    sed -i 's|^SITES_RULE=.*|SITES_RULE=${NEW_RULE}|' ${GITOPS_DIR}/erpnext-one.env
    echo 'Updated SITES_RULE to: ${NEW_RULE}'
  "

  # Regenerate resolved YAML with new routing rule
  echo "    Regenerating erpnext-one.yaml..."
  remote "
    cd ${REPO_DIR}
    docker compose \
      --project-name erpnext-one \
      --env-file ${GITOPS_DIR}/erpnext-one.env \
      -f compose.yaml \
      -f overrides/compose.redis.yaml \
      -f overrides/compose.multi-bench.yaml \
      -f overrides/compose.multi-bench-ssl.yaml \
      config > ${GITOPS_DIR}/erpnext-one.yaml
    echo 'YAML regenerated.'
  "

  # Restart only frontend container to pick up new Traefik labels
  echo "    Restarting frontend container..."
  remote "
    docker compose --project-name erpnext-one \
      -f ${GITOPS_DIR}/erpnext-one.yaml \
      up -d --no-deps frontend
  "
  echo "    Traefik routing updated."
fi

# ─── Step 3: Create Frappe site ───────────────────────────────────────────────
echo ">>> [3/4] Creating Frappe site: ${SITE_NAME}..."

SITE_EXISTS=$(remote "
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    exec -T backend \
    bash -c 'ls /home/frappe/frappe-bench/sites/ 2>/dev/null' | \
  grep -c '${SITE_NAME}' || echo 0
" 2>/dev/null || echo "0")

if [[ "${SITE_EXISTS}" -gt "0" ]]; then
  echo "    Site '${SITE_NAME}' already exists. Skipping bench new-site."
else
  remote "
    docker compose --project-name erpnext-one \
      -f ${GITOPS_DIR}/erpnext-one.yaml \
      exec -T backend \
      bench new-site \
        --mariadb-user-host-login-scope='%' \
        --db-root-password '${DB_PASSWORD}' \
        --admin-password '${ADMIN_PASSWORD}' \
        --install-app erpnext \
        '${SITE_NAME}'
  "
  echo "    Site created."
fi

# ─── Step 4: Install additional apps ─────────────────────────────────────────
echo ">>> [4/4] Installing apps: ${APPS_CSV}..."
IFS=',' read -ra APP_LIST <<< "${APPS_CSV}"
for APP in "${APP_LIST[@]}"; do
  APP="$(echo "${APP}" | tr -d ' ')"
  if [[ "${APP}" == "erpnext" ]]; then
    continue  # already installed via --install-app erpnext above
  fi
  echo "    Installing: ${APP}"
  remote "
    docker compose --project-name erpnext-one \
      -f ${GITOPS_DIR}/erpnext-one.yaml \
      exec -T backend \
      bench --site '${SITE_NAME}' install-app '${APP}'
  " || echo "    WARNING: Failed to install ${APP} — may already be installed."
done

echo ""
echo "============================================================"
echo "  Tenant provisioned!"
echo ""
echo "  Site:     https://${SITE_NAME}"
echo "  Username: Administrator"
echo "  Password: (your ADMIN_PASSWORD from .env)"
echo "  Apps:     ${APPS_CSV}"
echo ""
echo "  NOTE: DNS propagation takes 5–30 min."
echo "  NOTE: Let's Encrypt TLS cert issues automatically on first"
echo "        HTTPS request once DNS resolves."
echo "============================================================"
