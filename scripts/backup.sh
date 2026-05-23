#!/usr/bin/env bash
# =============================================================================
# backup.sh — Back up all Frappe sites to Google Cloud Storage
#
# Designed to run as a cron job ON THE GCE VM:
#   0 2 * * * /opt/scripts/backup.sh >> /var/log/erp-backup.log 2>&1
#
# Set up the cron job with:
#   bash scripts/setup-backup-cron.sh
#
# For on-demand backup from local machine:
#   gcloud compute ssh erp-server --project=neuroagro-erp-saas \
#     --zone=us-central1-a --command='/opt/scripts/backup.sh'
# =============================================================================

set -euo pipefail

GITOPS_DIR="/opt/gitops"
GCS_BUCKET="${GCS_BACKUP_BUCKET:-neuroagro-erp-backups}"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
LOG_PREFIX="[${TIMESTAMP}]"
RETAIN_DAYS=7   # Local backup retention in days

echo "${LOG_PREFIX} =========================================="
echo "${LOG_PREFIX} NeuroAgro ERP — Backup Started"
echo "${LOG_PREFIX} =========================================="

# ─── Verify bench is running ──────────────────────────────────────────────────
if ! docker compose --project-name erpnext-one \
     -f "${GITOPS_DIR}/erpnext-one.yaml" \
     ps --status running backend &>/dev/null; then
  echo "${LOG_PREFIX} ERROR: ERPNext backend is not running. Aborting backup."
  exit 1
fi

# ─── Get list of active sites ─────────────────────────────────────────────────
SITES=$(docker compose --project-name erpnext-one \
  -f "${GITOPS_DIR}/erpnext-one.yaml" \
  exec -T backend \
  bash -c "ls /home/frappe/frappe-bench/sites/ 2>/dev/null | \
           grep -v '^assets$' | \
           grep -v '^apps.txt$' | \
           grep '\\.'" 2>/dev/null || echo "")

if [[ -z "${SITES}" ]]; then
  echo "${LOG_PREFIX} WARNING: No sites found to back up."
  exit 0
fi

echo "${LOG_PREFIX} Sites to back up: $(echo "${SITES}" | tr '\n' ' ')"

# ─── Create bench backup for each site ───────────────────────────────────────
BACKUP_SUCCESS=0
BACKUP_FAILED=0

while IFS= read -r SITE; do
  [[ -z "${SITE}" ]] && continue
  echo "${LOG_PREFIX} Backing up site: ${SITE}"

  if docker compose --project-name erpnext-one \
     -f "${GITOPS_DIR}/erpnext-one.yaml" \
     exec -T backend \
     bench --site "${SITE}" backup --with-files 2>&1 | \
     grep -E "Backup|backup|error|Error" | head -5; then
    echo "${LOG_PREFIX}   ✓ ${SITE} backed up successfully"
    BACKUP_SUCCESS=$((BACKUP_SUCCESS + 1))
  else
    echo "${LOG_PREFIX}   ✗ ${SITE} backup failed"
    BACKUP_FAILED=$((BACKUP_FAILED + 1))
  fi
done <<< "${SITES}"

# ─── Upload backup files to GCS ───────────────────────────────────────────────
echo "${LOG_PREFIX} Uploading backup files to gs://${GCS_BUCKET}/backups/${TIMESTAMP}/"

# Copy from within the container — the VM's SA has objectAdmin on the bucket
docker compose --project-name erpnext-one \
  -f "${GITOPS_DIR}/erpnext-one.yaml" \
  exec -T backend \
  bash -c "
    find /home/frappe/frappe-bench/sites \
      -path '*/private/backups/*.gz' \
      -newer /home/frappe/frappe-bench/sites/.last_backup \
      -type f \
      2>/dev/null | head -100
  " > /tmp/erp_backup_files.txt 2>/dev/null || true

if [[ -s /tmp/erp_backup_files.txt ]]; then
  # Use gsutil from the host VM (available via gcloud SDK or docker)
  while IFS= read -r BACKUP_FILE; do
    [[ -z "${BACKUP_FILE}" ]] && continue
    # Map container path to host volume path
    # The sites volume is typically at /var/lib/docker/volumes/erpnext-one_sites/_data/
    VOLUME_PATH=$(docker volume inspect erpnext-one_sites \
      --format '{{.Mountpoint}}' 2>/dev/null || echo "")
    if [[ -n "${VOLUME_PATH}" ]]; then
      HOST_FILE="${VOLUME_PATH}${BACKUP_FILE#/home/frappe/frappe-bench/sites}"
      if [[ -f "${HOST_FILE}" ]]; then
        gsutil cp "${HOST_FILE}" \
          "gs://${GCS_BUCKET}/backups/${TIMESTAMP}/" && \
          echo "${LOG_PREFIX}   Uploaded: $(basename "${HOST_FILE}")"
      fi
    fi
  done < /tmp/erp_backup_files.txt
  rm -f /tmp/erp_backup_files.txt
else
  echo "${LOG_PREFIX} WARNING: No new backup files found to upload."
fi

# Mark last backup time
docker compose --project-name erpnext-one \
  -f "${GITOPS_DIR}/erpnext-one.yaml" \
  exec -T backend \
  touch /home/frappe/frappe-bench/sites/.last_backup 2>/dev/null || true

# ─── Clean up local backups older than RETAIN_DAYS ────────────────────────────
echo "${LOG_PREFIX} Removing local backups older than ${RETAIN_DAYS} days..."
docker compose --project-name erpnext-one \
  -f "${GITOPS_DIR}/erpnext-one.yaml" \
  exec -T backend \
  find /home/frappe/frappe-bench/sites \
    -path "*/private/backups/*.gz" \
    -mtime "+${RETAIN_DAYS}" \
    -delete 2>/dev/null || true

echo "${LOG_PREFIX} =========================================="
echo "${LOG_PREFIX} Backup Complete"
echo "${LOG_PREFIX}   Sites backed up:  ${BACKUP_SUCCESS}"
echo "${LOG_PREFIX}   Sites failed:     ${BACKUP_FAILED}"
echo "${LOG_PREFIX}   GCS path:         gs://${GCS_BUCKET}/backups/${TIMESTAMP}/"
echo "${LOG_PREFIX} =========================================="

# Exit with error code if any sites failed
[[ ${BACKUP_FAILED} -gt 0 ]] && exit 1 || exit 0
