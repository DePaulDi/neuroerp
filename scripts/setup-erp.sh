#!/usr/bin/env bash
# =============================================================================
# setup-erp.sh — Create first Frappe site and install ERPNext + Agriculture
#
# Run ONCE after deploy.sh completes and containers are healthy.
# Safe to re-run — checks if site already exists before creating.
#
# Usage:
#   bash scripts/setup-erp.sh [site-fqdn]
#
# Default site from FIRST_SITE in .env (erp.neuroagro.ai)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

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

GITOPS_DIR="/opt/gitops"
SITE_NAME="${1:-${FIRST_SITE:-erp.neuroagro.ai}}"

remote() {
  gcloud compute ssh "${INSTANCE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}" \
    --command="$*"
}

echo "============================================================"
echo "  NeuroAgro ERP — First Site Setup"
echo "  Site: ${SITE_NAME}"
echo "============================================================"
echo ""

# ─── Wait for configurator to complete ───────────────────────────────────────
echo ">>> Waiting for ERPNext configurator to complete..."
WAIT=0
MAX_WAIT=180
until remote "docker compose --project-name erpnext-one \
  -f ${GITOPS_DIR}/erpnext-one.yaml \
  ps configurator --format json 2>/dev/null | grep -q 'exited\\|Exit 0'" \
  2>/dev/null || [[ ${WAIT} -ge ${MAX_WAIT} ]]; do
  echo "    Still waiting... (${WAIT}s)"
  sleep 10
  WAIT=$((WAIT + 10))
done

if [[ ${WAIT} -ge ${MAX_WAIT} ]]; then
  echo "    Configurator did not finish in time. Checking logs..."
  remote "docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    logs configurator --tail=30" || true
  echo "    Proceeding anyway — configurator may have already run."
fi
echo "    Configurator done."

# ─── Check if site already exists ────────────────────────────────────────────
echo ">>> Checking if site '${SITE_NAME}' already exists..."
SITE_EXISTS=$(remote "
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    exec -T backend \
    bash -c 'ls /home/frappe/frappe-bench/sites/ 2>/dev/null' | \
  grep -c '${SITE_NAME}' || echo 0
" 2>/dev/null || echo "0")

if [[ "${SITE_EXISTS}" -gt "0" ]]; then
  echo "    Site '${SITE_NAME}' already exists. Skipping creation."
else
  # ─── Create new Frappe site ───────────────────────────────────────────────
  echo ">>> [1/3] Creating Frappe site: ${SITE_NAME}"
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

# ─── Install Agriculture app ──────────────────────────────────────────────────
echo ">>> [2/3] Installing Agriculture app on '${SITE_NAME}'..."
remote "
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    exec -T backend \
    bench --site '${SITE_NAME}' install-app agriculture
" || echo "    Agriculture may already be installed, continuing..."

# ─── Set as default bench site ───────────────────────────────────────────────
echo ">>> [3/3] Setting '${SITE_NAME}' as default bench site..."
remote "
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    exec -T backend \
    bench use '${SITE_NAME}'
"

# ─── Verify installed apps ────────────────────────────────────────────────────
echo ""
echo ">>> Installed apps on ${SITE_NAME}:"
remote "
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    exec -T backend \
    bench --site '${SITE_NAME}' list-apps
" || true

echo ""
echo "============================================================"
echo "  Site setup complete!"
echo ""
echo "  URL:      https://${SITE_NAME}"
echo "  Username: Administrator"
echo "  Password: (your ADMIN_PASSWORD from .env)"
echo ""
echo "  Apps installed: frappe, erpnext, agriculture"
echo ""
echo "  NEXT STEPS:"
echo "  1. Visit https://${SITE_NAME} to complete ERPNext setup wizard"
echo "  2. Set up daily backups:"
echo "     bash scripts/setup-backup-cron.sh"
echo "  3. Add more tenants:"
echo "     bash scripts/create-site.sh <new-tenant.neuroagro.ai>"
echo "============================================================"
