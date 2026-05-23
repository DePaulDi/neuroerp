#!/usr/bin/env bash
# =============================================================================
# gcp-setup.sh — Provision GCP infrastructure for NeuroAgro ERP SaaS
#
# Prerequisites:
#   - gcloud CLI authenticated:  gcloud auth login depaulynwa@gmail.com
#   - .env file populated with GCP_BILLING_ACCOUNT and other values
#
# Usage:
#   bash scripts/gcp-setup.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# Load .env
if [[ ! -f "${ROOT_DIR}/.env" ]]; then
  echo "ERROR: ${ROOT_DIR}/.env not found. Copy .env.example to .env and fill in values."
  exit 1
fi
# shellcheck source=/dev/null
source "${ROOT_DIR}/.env"

# ─── Validate required vars ───────────────────────────────────────────────────
: "${GCP_PROJECT_ID:?GCP_PROJECT_ID must be set in .env}"
: "${GCP_BILLING_ACCOUNT:?GCP_BILLING_ACCOUNT must be set in .env}"
: "${GCP_REGION:?GCP_REGION must be set in .env}"
: "${GCP_ZONE:?GCP_ZONE must be set in .env}"
: "${INSTANCE_NAME:?INSTANCE_NAME must be set in .env}"
: "${STATIC_IP_NAME:?STATIC_IP_NAME must be set in .env}"
: "${EMAIL:?EMAIL must be set in .env}"

MACHINE_TYPE="e2-standard-4"
BOOT_DISK_SIZE="100GB"
BOOT_DISK_TYPE="pd-ssd"
IMAGE_FAMILY="ubuntu-2204-lts"
IMAGE_PROJECT="ubuntu-os-cloud"
FIREWALL_TAG="erp-server"
DNS_ZONE_NAME="neuroagro-ai"
DOMAIN_FQDN="${DOMAIN:-neuroagro.ai}."   # trailing dot = FQDN
ERP_FQDN="${ERP_SUBDOMAIN:-erp.neuroagro.ai}."
TRAEFIK_FQDN="${TRAEFIK_DOMAIN:-traefik.erp.neuroagro.ai}."
BACKUP_BUCKET="${GCS_BACKUP_BUCKET:-neuroagro-erp-backups}"

echo "============================================================"
echo "  NeuroAgro ERP — GCP Infrastructure Setup"
echo "  Project:  ${GCP_PROJECT_ID}"
echo "  Region:   ${GCP_REGION} / Zone: ${GCP_ZONE}"
echo "============================================================"
echo ""

# ─── Step 1: Create GCP project ───────────────────────────────────────────────
echo ">>> [1/8] Creating GCP project: ${GCP_PROJECT_ID}"

# Check if the authenticated account already owns this project
OWNED=$(gcloud projects list --filter="projectId=${GCP_PROJECT_ID}" --format="value(projectId)" 2>/dev/null)
if [[ "${OWNED}" == "${GCP_PROJECT_ID}" ]]; then
  echo "    Project already exists and is owned by you, skipping creation."
else
  # Try to create; if ID is taken globally, append a 4-char hex suffix
  if ! gcloud projects create "${GCP_PROJECT_ID}" --name="NeuroAgro ERP SaaS" 2>/dev/null; then
    SUFFIX=$(openssl rand -hex 2)
    GCP_PROJECT_ID="${GCP_PROJECT_ID}-${SUFFIX}"
    echo "    Project ID was taken. Using: ${GCP_PROJECT_ID}"
    echo "    Update GCP_PROJECT_ID=${GCP_PROJECT_ID} in your .env to persist this."
    gcloud projects create "${GCP_PROJECT_ID}" --name="NeuroAgro ERP SaaS"
  fi
fi

gcloud config set project "${GCP_PROJECT_ID}"
gcloud config set compute/region "${GCP_REGION}"
gcloud config set compute/zone "${GCP_ZONE}"

echo ">>> [1/8] Linking billing account: ${GCP_BILLING_ACCOUNT}"
gcloud billing projects link "${GCP_PROJECT_ID}" \
  --billing-account="${GCP_BILLING_ACCOUNT}"

# ─── Step 2: Enable APIs ──────────────────────────────────────────────────────
echo ">>> [2/8] Enabling required APIs (takes 60–120 seconds)..."
gcloud services enable \
  compute.googleapis.com \
  dns.googleapis.com \
  storage.googleapis.com \
  secretmanager.googleapis.com \
  logging.googleapis.com \
  monitoring.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  --project="${GCP_PROJECT_ID}"
echo "    APIs enabled."

# ─── Step 3: Reserve static external IP ───────────────────────────────────────
echo ">>> [3/8] Reserving static IP: ${STATIC_IP_NAME}"
if gcloud compute addresses describe "${STATIC_IP_NAME}" \
   --region="${GCP_REGION}" --project="${GCP_PROJECT_ID}" &>/dev/null; then
  echo "    Static IP already reserved."
else
  gcloud compute addresses create "${STATIC_IP_NAME}" \
    --region="${GCP_REGION}" \
    --project="${GCP_PROJECT_ID}"
fi

STATIC_IP=$(gcloud compute addresses describe "${STATIC_IP_NAME}" \
  --region="${GCP_REGION}" \
  --project="${GCP_PROJECT_ID}" \
  --format="value(address)")
echo "    Static IP: ${STATIC_IP}"

# ─── Step 4: Create GCE instance ──────────────────────────────────────────────
echo ">>> [4/8] Creating GCE instance: ${INSTANCE_NAME}"
if gcloud compute instances describe "${INSTANCE_NAME}" \
   --zone="${GCP_ZONE}" --project="${GCP_PROJECT_ID}" &>/dev/null; then
  echo "    Instance already exists, skipping creation."
else
  gcloud compute instances create "${INSTANCE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}" \
    --machine-type="${MACHINE_TYPE}" \
    --image-family="${IMAGE_FAMILY}" \
    --image-project="${IMAGE_PROJECT}" \
    --boot-disk-size="${BOOT_DISK_SIZE}" \
    --boot-disk-type="${BOOT_DISK_TYPE}" \
    --boot-disk-auto-delete \
    --address="${STATIC_IP}" \
    --tags="${FIREWALL_TAG}" \
    --metadata=enable-oslogin=TRUE \
    --scopes=cloud-platform,logging-write,monitoring-write,storage-rw \
    --labels=env=production,app=erpnext,project=neuroagro
  echo "    Instance created."
fi

# ─── Step 5: Firewall rules ───────────────────────────────────────────────────
echo ">>> [5/8] Configuring firewall rules"

create_fw_rule() {
  local name="$1" protocol_port="$2" description="$3"
  if gcloud compute firewall-rules describe "${name}" \
     --project="${GCP_PROJECT_ID}" &>/dev/null; then
    echo "    Firewall rule '${name}' already exists."
  else
    gcloud compute firewall-rules create "${name}" \
      --project="${GCP_PROJECT_ID}" \
      --direction=INGRESS \
      --priority=1000 \
      --network=default \
      --action=ALLOW \
      --rules="${protocol_port}" \
      --source-ranges=0.0.0.0/0 \
      --target-tags="${FIREWALL_TAG}" \
      --description="${description}"
    echo "    Created: ${name}"
  fi
}

create_fw_rule "erp-allow-http"  "tcp:80"  "ERPNext: allow HTTP → Traefik"
create_fw_rule "erp-allow-https" "tcp:443" "ERPNext: allow HTTPS → Traefik TLS"
create_fw_rule "erp-allow-ssh"   "tcp:22"  "ERPNext: admin SSH access"

# ─── Step 6: Cloud DNS ────────────────────────────────────────────────────────
echo ">>> [6/8] Configuring Cloud DNS"

if gcloud dns managed-zones describe "${DNS_ZONE_NAME}" \
   --project="${GCP_PROJECT_ID}" &>/dev/null; then
  echo "    DNS zone '${DNS_ZONE_NAME}' already exists."
else
  gcloud dns managed-zones create "${DNS_ZONE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --dns-name="${DOMAIN_FQDN}" \
    --description="NeuroAgro.ai DNS managed zone" \
    --visibility=public
  echo "    DNS zone created."
  echo ""
  echo "    *** ACTION REQUIRED ***"
  echo "    If neuroagro.ai is not already on Google Cloud DNS, update your"
  echo "    domain registrar to use these nameservers:"
  gcloud dns managed-zones describe "${DNS_ZONE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --format="value(nameServers)" | tr ';' '\n' | sed 's/^/      /'
  echo ""
fi

create_dns_a_record() {
  local fqdn="$1"
  if gcloud dns record-sets describe "${fqdn}" \
     --project="${GCP_PROJECT_ID}" \
     --zone="${DNS_ZONE_NAME}" \
     --type=A &>/dev/null; then
    echo "    DNS A record for ${fqdn} already exists."
  else
    gcloud dns record-sets create "${fqdn}" \
      --project="${GCP_PROJECT_ID}" \
      --zone="${DNS_ZONE_NAME}" \
      --type=A \
      --ttl=300 \
      --rrdatas="${STATIC_IP}"
    echo "    Created DNS A record: ${fqdn} → ${STATIC_IP}"
  fi
}

create_dns_a_record "${ERP_FQDN}"
create_dns_a_record "${TRAEFIK_FQDN}"

# ─── Step 7: Cloud Storage backup bucket ─────────────────────────────────────
echo ">>> [7/8] Creating backup bucket: gs://${BACKUP_BUCKET}"

if gsutil ls "gs://${BACKUP_BUCKET}" &>/dev/null; then
  echo "    Bucket already exists."
else
  gsutil mb \
    -p "${GCP_PROJECT_ID}" \
    -c STANDARD \
    -l "${GCP_REGION}" \
    -b on \
    "gs://${BACKUP_BUCKET}"

  gsutil versioning set on "gs://${BACKUP_BUCKET}"

  # Delete objects older than 90 days
  cat > /tmp/erp_lifecycle.json <<'LIFECYCLE'
{
  "rule": [
    {
      "action": {"type": "Delete"},
      "condition": {"age": 90}
    }
  ]
}
LIFECYCLE
  gsutil lifecycle set /tmp/erp_lifecycle.json "gs://${BACKUP_BUCKET}"
  rm -f /tmp/erp_lifecycle.json

  # Grant VM service account access
  PROJECT_NUMBER=$(gcloud projects describe "${GCP_PROJECT_ID}" \
    --format="value(projectNumber)")
  SA_EMAIL="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  gsutil iam ch "serviceAccount:${SA_EMAIL}:objectAdmin" "gs://${BACKUP_BUCKET}"
  echo "    Backup bucket created: gs://${BACKUP_BUCKET}"
fi

# ─── Step 8: Secret Manager ───────────────────────────────────────────────────
echo ">>> [8/8] Creating Secret Manager secrets"

for SECRET_NAME in db-password admin-password smtp-password traefik-hashed-password; do
  if gcloud secrets describe "${SECRET_NAME}" \
     --project="${GCP_PROJECT_ID}" &>/dev/null; then
    echo "    Secret '${SECRET_NAME}' already exists."
  else
    gcloud secrets create "${SECRET_NAME}" \
      --project="${GCP_PROJECT_ID}" \
      --replication-policy=automatic \
      --labels=app=erpnext
    echo "    Created secret: ${SECRET_NAME}"
  fi
done

# ─── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "============================================================"
echo "  GCP Infrastructure Provisioning Complete!"
echo "============================================================"
echo "  Project:     ${GCP_PROJECT_ID}"
echo "  VM:          ${INSTANCE_NAME} (${GCP_ZONE}) — ${MACHINE_TYPE}"
echo "  Static IP:   ${STATIC_IP}"
echo "  ERP URL:     https://${ERP_SUBDOMAIN:-erp.neuroagro.ai}"
echo "  Backups:     gs://${BACKUP_BUCKET}"
echo ""
echo "  NEXT STEPS:"
echo "  1. Store secret values:"
echo "     echo -n 'YOUR_DB_PASS' | gcloud secrets versions add db-password \\"
echo "       --data-file=- --project=${GCP_PROJECT_ID}"
echo "     (repeat for admin-password, smtp-password)"
echo ""
echo "  2. Wait for DNS to propagate (verify with: dig ${ERP_SUBDOMAIN:-erp.neuroagro.ai})"
echo ""
echo "  3. Populate .env with DB_PASSWORD and ADMIN_PASSWORD, then run:"
echo "     bash scripts/deploy.sh"
echo "============================================================"
