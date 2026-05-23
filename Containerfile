# syntax=docker/dockerfile:1.7
# =============================================================================
# NeuroAgro ERP — Custom ERPNext v15 image with Agriculture app
#
# Build using the official frappe_docker layered build system:
#
#   cd /opt/frappe_docker
#   docker build \
#     --build-arg=FRAPPE_PATH=https://github.com/frappe/frappe \
#     --build-arg=FRAPPE_BRANCH=version-15 \
#     --secret=id=apps_json,src=apps.json \
#     --tag=neuroagro/erpnext-agriculture:v15 \
#     --file=/path/to/this/Containerfile \
#     .
#
# This uses the frappe_docker layered Containerfile as a base and injects
# our apps.json which adds the agriculture app alongside erpnext.
# =============================================================================

# Re-use the official frappe_docker layered Containerfile with our apps.json.
# The actual build is delegated to frappe_docker's images/layered/Containerfile,
# which reads apps.json via BuildKit secret to install apps from source.
#
# This file is a thin wrapper that sets the correct secret source.
# See deploy.sh for the exact docker build invocation.

ARG FRAPPE_PATH=https://github.com/frappe/frappe
ARG FRAPPE_BRANCH=version-15
ARG PYTHON_VERSION=3.11.9
ARG NODE_VERSION=18.20.4

# Use frappe_docker's own layered Containerfile (referenced from the cloned repo context).
# The build context must be the frappe_docker repo root when building.

# shellcheck disable=all
# This Containerfile is used as --file= override, not a standalone build.
# The actual multi-stage build is in frappe_docker/images/layered/Containerfile.
# We replicate the critical parts here as a standalone fallback:

FROM frappe/erpnext:v15 AS production

USER root
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends git \
    && rm -rf /var/lib/apt/lists/*

USER frappe
WORKDIR /home/frappe/frappe-bench

# Install the agriculture app into the bench environment.
# Note: sites/ is a Docker volume at runtime; we only need the app code here.
RUN --mount=type=secret,id=apps_json,target=/tmp/apps.json \
    bench get-app \
        --branch develop \
        agriculture \
        https://github.com/frappe/agriculture \
    && echo "agriculture installed"
