#!/usr/bin/env bash
# =============================================================================
# deploy.sh — Bootstrap GCE VM: install Docker, build ERPNext image, start stack
#
# Run from your LOCAL machine. SSHes into the VM and executes all setup steps.
# Safe to re-run — most steps are idempotent.
#
# Usage:
#   bash scripts/deploy.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# Load .env
if [[ ! -f "${ROOT_DIR}/.env" ]]; then
  echo "ERROR: ${ROOT_DIR}/.env not found. Copy .env.example and fill in values."
  exit 1
fi
# shellcheck source=/dev/null
source "${ROOT_DIR}/.env"

: "${GCP_PROJECT_ID:?GCP_PROJECT_ID must be set}"
: "${GCP_ZONE:?GCP_ZONE must be set}"
: "${INSTANCE_NAME:?INSTANCE_NAME must be set}"
: "${DB_PASSWORD:?DB_PASSWORD must be set}"
: "${EMAIL:?EMAIL must be set}"

# ─── Validate active gcloud account owns the project ─────────────────────────
ACTIVE_ACCOUNT=$(gcloud config get-value account 2>/dev/null)
OWNED=$(gcloud projects list --filter="projectId=${GCP_PROJECT_ID}" \
  --format="value(projectId)" 2>/dev/null)
if [[ "${OWNED}" != "${GCP_PROJECT_ID}" ]]; then
  echo "ERROR: Active gcloud account '${ACTIVE_ACCOUNT}' does not own project '${GCP_PROJECT_ID}'."
  echo "       Switch accounts with: gcloud config set account <owner-email>"
  echo "       Then re-run: bash scripts/gcp-setup.sh first, then bash scripts/deploy.sh"
  exit 1
fi

# ─── Verify compute API is enabled (gcp-setup.sh must have run first) ─────────
COMPUTE_API=$(gcloud services list --enabled --filter="name:compute.googleapis.com" \
  --project="${GCP_PROJECT_ID}" --format="value(name)" 2>/dev/null)
if [[ -z "${COMPUTE_API}" ]]; then
  echo "ERROR: compute.googleapis.com is not enabled on ${GCP_PROJECT_ID}."
  echo "       Run 'bash scripts/gcp-setup.sh' first to enable all required APIs."
  exit 1
fi

REPO_DIR="/opt/frappe_docker"
GITOPS_DIR="/opt/gitops"
SCRIPTS_DIR="/opt/scripts"
COMPOSE_VERSION="v2.27.1"

# ─── Helpers ──────────────────────────────────────────────────────────────────
remote() {
  gcloud compute ssh "${INSTANCE_NAME}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}" \
    --command="$*"
}

upload() {
  local src="$1" dst="$2"
  gcloud compute scp "${src}" "${INSTANCE_NAME}:${dst}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}"
}

upload_dir() {
  local src="$1" dst="$2"
  gcloud compute scp --recurse "${src}" "${INSTANCE_NAME}:${dst}" \
    --project="${GCP_PROJECT_ID}" \
    --zone="${GCP_ZONE}"
}

echo "============================================================"
echo "  NeuroAgro ERP — VM Bootstrap & Deployment"
echo "  Instance: ${INSTANCE_NAME} (${GCP_ZONE})"
echo "============================================================"
echo ""

# ─── Phase 1: Install Docker Engine ──────────────────────────────────────────
echo ">>> [1/7] Installing Docker Engine on VM..."
remote "
  set -e
  if docker --version &>/dev/null; then
    echo 'Docker already installed:'
    docker --version
  else
    sudo apt-get update -qq
    curl -fsSL https://get.docker.com | sudo bash
    sudo usermod -aG docker \$USER
    sudo systemctl enable --now docker
    echo 'Docker installed.'
  fi
"

echo ">>> [1/7] Installing Docker Compose v2 plugin..."
remote "
  set -e
  DOCKER_CONFIG=\${DOCKER_CONFIG:-\$HOME/.docker}
  mkdir -p \$DOCKER_CONFIG/cli-plugins
  if docker compose version &>/dev/null; then
    echo 'Docker Compose already installed:' \$(docker compose version)
  else
    curl -fsSL https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-x86_64 \
      -o \$DOCKER_CONFIG/cli-plugins/docker-compose
    chmod +x \$DOCKER_CONFIG/cli-plugins/docker-compose
    echo 'Docker Compose installed:' \$(docker compose version)
  fi
"

# ─── Phase 2: Clone frappe_docker ─────────────────────────────────────────────
echo ">>> [2/7] Cloning frappe_docker repository..."
remote "
  set -e
  if [[ -d '${REPO_DIR}' ]]; then
    echo 'frappe_docker already cloned. Pulling latest...'
    cd ${REPO_DIR} && sudo git pull --ff-only
  else
    sudo git clone --depth=1 https://github.com/frappe/frappe_docker.git ${REPO_DIR}
    sudo chown -R \$USER:\$USER ${REPO_DIR}
    echo 'frappe_docker cloned to ${REPO_DIR}'
  fi
  sudo mkdir -p ${GITOPS_DIR} ${SCRIPTS_DIR}
  sudo chown -R \$USER:\$USER ${GITOPS_DIR} ${SCRIPTS_DIR}
"

# ─── Phase 3: Upload apps.json and build custom image ─────────────────────────
echo ">>> [3/7] Uploading apps.json..."
upload "${ROOT_DIR}/apps.json" "${REPO_DIR}/apps.json"

echo ">>> [3/7] Building custom image neuroagro/erpnext-agriculture:v15"
echo "    (This takes 20–45 minutes on first build)"
remote "
  set -e
  if docker image inspect neuroagro/erpnext-agriculture:v15 &>/dev/null; then
    echo 'Custom image already exists. Skipping build.'
    echo 'To force rebuild: docker rmi neuroagro/erpnext-agriculture:v15'
  else
    export DOCKER_BUILDKIT=1
    cd ${REPO_DIR}
    docker build \
      --no-cache \
      --build-arg=FRAPPE_PATH=https://github.com/frappe/frappe \
      --build-arg=FRAPPE_BRANCH=version-15 \
      --secret=id=apps_json,src=apps.json \
      --tag=neuroagro/erpnext-agriculture:v15 \
      --file=images/layered/Containerfile \
      .
    echo 'Image built: neuroagro/erpnext-agriculture:v15'
  fi
"

# ─── Phase 4: Write environment files locally and upload via scp ──────────────
echo ">>> [4/7] Writing environment files to ${GITOPS_DIR}..."

# Generate hashed password locally (openssl passwd -apr1 produces $apr1$... format)
HASHED_PW=$(printf '%s' "${TRAEFIK_ADMIN_PASS:-changeit}" | openssl passwd -apr1 -stdin)

TMPDIR_ENV=$(mktemp -d)
trap 'rm -rf "${TMPDIR_ENV}"' EXIT

# traefik.env — written locally so no shell-escaping issues with HASHED_PW
cat > "${TMPDIR_ENV}/traefik.env" <<EOF
TRAEFIK_DOMAIN=${TRAEFIK_DOMAIN:-traefik.erp.neuroagro.ai}
EMAIL=${EMAIL}
HASHED_PASSWORD=${HASHED_PW}
EOF

# mariadb.env
cat > "${TMPDIR_ENV}/mariadb.env" <<EOF
DB_PASSWORD=${DB_PASSWORD}
EOF

# erpnext-one.env
# FRAPPE_SITE_NAME_HEADER uses $$ to prevent docker compose from interpolating $host
cat > "${TMPDIR_ENV}/erpnext-one.env" <<EOF
CUSTOM_IMAGE=neuroagro/erpnext-agriculture
CUSTOM_TAG=v15
PULL_POLICY=never
ERPNEXT_VERSION=v15
DB_PASSWORD=${DB_PASSWORD}
DB_HOST=mariadb-database
DB_PORT=3306
ROUTER=erpnext-one
SITES_RULE=${SITES_RULE:-Host(\`erp.neuroagro.ai\`)}
BENCH_NETWORK=erpnext-one
FRAPPE_SITE_NAME_HEADER=\$\$host
EMAIL=${EMAIL}
EOF

# Ensure gitops dir exists on VM, then upload all three files
remote "mkdir -p ${GITOPS_DIR}"
upload "${TMPDIR_ENV}/traefik.env"     "${GITOPS_DIR}/traefik.env"
upload "${TMPDIR_ENV}/mariadb.env"     "${GITOPS_DIR}/mariadb.env"
upload "${TMPDIR_ENV}/erpnext-one.env" "${GITOPS_DIR}/erpnext-one.env"
echo "    Environment files uploaded."

# Upload helper scripts to the VM
echo ">>> [4/7] Uploading management scripts to VM..."
upload "${ROOT_DIR}/scripts/backup.sh" "${SCRIPTS_DIR}/backup.sh"
remote "chmod +x ${SCRIPTS_DIR}/backup.sh"

# ─── Phase 5: Start Traefik ───────────────────────────────────────────────────
echo ">>> [5/7] Starting Traefik (reverse proxy + Let's Encrypt)..."
remote "
  set -e
  cd ${REPO_DIR}
  docker compose --project-name traefik \
    --env-file ${GITOPS_DIR}/traefik.env \
    -f overrides/compose.traefik.yaml \
    -f overrides/compose.traefik-ssl.yaml \
    up -d
  echo 'Traefik started.'
"

# ─── Phase 6: Start shared MariaDB ───────────────────────────────────────────
echo ">>> [6/7] Starting shared MariaDB..."
remote "
  set -e
  cd ${REPO_DIR}
  docker compose --project-name mariadb \
    --env-file ${GITOPS_DIR}/mariadb.env \
    -f overrides/compose.mariadb-shared.yaml \
    up -d
  echo 'MariaDB started. Waiting 20 seconds for DB to be ready...'
  sleep 20
"

# ─── Phase 7: Generate resolved YAML and start ERPNext bench ─────────────────
echo ">>> [7/7] Generating erpnext-one.yaml and starting ERPNext bench..."
remote "
  set -e
  cd ${REPO_DIR}

  # Generate fully-resolved compose YAML (all env substitutions applied)
  docker compose \
    --project-name erpnext-one \
    --env-file ${GITOPS_DIR}/erpnext-one.env \
    -f compose.yaml \
    -f overrides/compose.redis.yaml \
    -f overrides/compose.multi-bench.yaml \
    -f overrides/compose.multi-bench-ssl.yaml \
    config > ${GITOPS_DIR}/erpnext-one.yaml

  echo 'Resolved compose YAML written to ${GITOPS_DIR}/erpnext-one.yaml'

  # Start the bench
  docker compose \
    --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    up -d

  echo 'ERPNext bench started.'
  echo ''
  echo 'Container status:'
  docker compose --project-name erpnext-one \
    -f ${GITOPS_DIR}/erpnext-one.yaml \
    ps
"

echo ""
echo "============================================================"
echo "  Deployment Complete!"
echo ""
echo "  All containers are starting. Wait ~60 seconds for the"
echo "  configurator container to finish, then run:"
echo "    bash scripts/setup-erp.sh"
echo ""
echo "  To check container status on the VM:"
echo "    gcloud compute ssh ${INSTANCE_NAME} --project=${GCP_PROJECT_ID} \\"
echo "      --zone=${GCP_ZONE} \\"
echo "      --command='docker ps -a'"
echo "============================================================"
