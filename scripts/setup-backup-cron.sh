#!/usr/bin/env bash
# =============================================================================
# setup-backup-cron.sh — Install daily backup cron job on the GCE VM
#
# Usage:
#   bash scripts/setup-backup-cron.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# shellcheck source=/dev/null
source "${ROOT_DIR}/.env"

: "${GCP_PROJECT_ID:?GCP_PROJECT_ID must be set}"
: "${GCP_ZONE:?GCP_ZONE must be set}"
: "${INSTANCE_NAME:?INSTANCE_NAME must be set}"

echo ">>> Installing backup cron job on ${INSTANCE_NAME}..."

# Upload backup script
gcloud compute scp "${ROOT_DIR}/scripts/backup.sh" \
  "${INSTANCE_NAME}:/opt/scripts/backup.sh" \
  --project="${GCP_PROJECT_ID}" \
  --zone="${GCP_ZONE}"

# Install cron job (daily at 02:00 UTC)
gcloud compute ssh "${INSTANCE_NAME}" \
  --project="${GCP_PROJECT_ID}" \
  --zone="${GCP_ZONE}" \
  --command="
    chmod +x /opt/scripts/backup.sh
    sudo touch /var/log/erp-backup.log
    sudo chown \$USER:\$USER /var/log/erp-backup.log

    # Add cron job if not already present
    CRON_JOB='0 2 * * * GCS_BACKUP_BUCKET=${GCS_BACKUP_BUCKET:-neuroagro-erp-backups} /opt/scripts/backup.sh >> /var/log/erp-backup.log 2>&1'
    (crontab -l 2>/dev/null | grep -v 'backup.sh'; echo \"\${CRON_JOB}\") | crontab -
    echo 'Cron job installed:'
    crontab -l | grep backup
  "

echo ">>> Backup cron installed. Daily backups run at 02:00 UTC."
echo "    Log file: /var/log/erp-backup.log on the VM"
