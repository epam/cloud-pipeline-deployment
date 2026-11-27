#!/bin/bash
# Helmfile cleanup: set the starting value of the pipeline.S_PIPELINE_RUN sequence, so separate
# Cloud Pipeline deployments sharing a VPC/region don't hand out colliding run IDs.
# Args: NAMESPACE
set -euo pipefail

NAMESPACE="${1:-}"
SEED="${CP_POST_DEPLOY_RUN_ID_SEED_NUMBER:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils/cloud-pipeline-utils.sh
source "$SCRIPT_DIR/utils/cloud-pipeline-utils.sh"

[ -z "$NAMESPACE" ] && usage

if [ -z "$SEED" ]; then
  echo "configure-run-id-seed: CP_POST_DEPLOY_RUN_ID_SEED_NUMBER not set, skipping."
  exit 0
fi

if ! [[ "$SEED" =~ ^[0-9]+$ ]]; then
  echo "ERROR: CP_POST_DEPLOY_RUN_ID_SEED_NUMBER='$SEED' is not a non-negative integer"
  exit 1
fi

for cmd in kubectl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required but not installed"; exit 1; }
done

DB_LABEL="cloud-pipeline/cp-api-db"
_db_pod=$(kubectl get pods -n "$NAMESPACE" -l "${DB_LABEL}=true" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -z "$_db_pod" ]; then
  echo "ERROR: no pod found with label ${DB_LABEL}=true in namespace ${NAMESPACE}"
  exit 1
fi

_db_name=$(kubectl get pod "$_db_pod" -n "$NAMESPACE" -o jsonpath="{.spec.containers[0].env[?(@.name=='POSTGRES_DB')].value}")
_db_user=$(kubectl get pod "$_db_pod" -n "$NAMESPACE" -o jsonpath="{.spec.containers[0].env[?(@.name=='POSTGRES_USER')].value}")
if [ -z "$_db_name" ] || [ -z "$_db_user" ]; then
  echo "ERROR: could not read POSTGRES_DB/POSTGRES_USER from pod ${_db_pod}"
  exit 1
fi

echo "configure-run-id-seed: setting pipeline.S_PIPELINE_RUN to restart at ${SEED} (pod=${_db_pod}, db=${_db_name})"
kubectl exec -n "$NAMESPACE" "$_db_pod" -- su - postgres -c \
  "psql -U '${_db_user}' -d '${_db_name}' -v ON_ERROR_STOP=1 -c \"ALTER SEQUENCE pipeline.S_PIPELINE_RUN RESTART WITH ${SEED};\""
echo "configure-run-id-seed: done."
