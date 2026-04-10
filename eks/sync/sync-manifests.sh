#!/usr/bin/env bash
# sync-manifests.sh — Sync Kubernetes manifests from primary to DR cluster
# Ensures the DR cluster has up-to-date workload definitions
# Run as a CronJob or after every deployment to primary
set -euo pipefail

PRIMARY_CLUSTER="${PRIMARY_CLUSTER:-eks-prod}"
DR_CLUSTER="${DR_CLUSTER:-eks-dr}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"
NAMESPACES="${NAMESPACES:-backend payments auth notifications}"
SYNC_DIR="/tmp/manifests-sync"

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }

mkdir -p "${SYNC_DIR}"

log "==> Syncing manifests: ${PRIMARY_CLUSTER} → ${DR_CLUSTER}"

# Configure kubeconfig for both clusters
aws eks update-kubeconfig \
  --name "${PRIMARY_CLUSTER}" \
  --region "${PRIMARY_REGION}" \
  --alias primary 2>/dev/null

aws eks update-kubeconfig \
  --name "${DR_CLUSTER}" \
  --region "${DR_REGION}" \
  --alias dr 2>/dev/null

SYNCED=0; FAILED=0; SKIPPED=0

for NS in ${NAMESPACES}; do
  log "-- Namespace: ${NS}"

  # Create namespace in DR if it doesn't exist
  kubectl --context=dr create namespace "${NS}" \
    --dry-run=client -o yaml | kubectl --context=dr apply -f - 2>/dev/null || true

  # Sync ConfigMaps (excluding system ones)
  while IFS= read -r cm; do
    [[ "${cm}" == "kube-root-ca.crt" ]] && continue
    kubectl --context=primary get configmap "${cm}" -n "${NS}" -o yaml 2>/dev/null \
      | sed 's/resourceVersion: .*//' \
      | sed 's/uid: .*//' \
      | kubectl --context=dr apply -f - 2>/dev/null \
      && { log "  ConfigMap synced: ${cm}"; SYNCED=$((SYNCED+1)); } \
      || { log "  ConfigMap FAILED: ${cm}"; FAILED=$((FAILED+1)); }
  done < <(kubectl --context=primary get configmap -n "${NS}" \
    --no-headers -o custom-columns=':metadata.name' 2>/dev/null)

  # Export Deployments (but scale them to 0 in DR)
  while IFS= read -r deploy; do
    kubectl --context=primary get deployment "${deploy}" -n "${NS}" -o yaml 2>/dev/null \
      | sed 's/resourceVersion: .*//' \
      | sed 's/uid: .*//' \
      | python3 -c "
import sys, yaml
data = yaml.safe_load(sys.stdin)
data['spec']['replicas'] = 0   # Scale to 0 in DR — scaled up during failover
print(yaml.dump(data, default_flow_style=False))
" 2>/dev/null \
      | kubectl --context=dr apply -f - 2>/dev/null \
      && { log "  Deployment synced (replicas=0): ${deploy}"; SYNCED=$((SYNCED+1)); } \
      || { log "  Deployment FAILED: ${deploy}"; FAILED=$((FAILED+1)); }
  done < <(kubectl --context=primary get deployment -n "${NS}" \
    --no-headers -o custom-columns=':metadata.name' 2>/dev/null)

  # Sync Services
  while IFS= read -r svc; do
    [[ "${svc}" == "kubernetes" ]] && continue
    kubectl --context=primary get service "${svc}" -n "${NS}" -o yaml 2>/dev/null \
      | sed 's/resourceVersion: .*//' \
      | sed 's/uid: .*//' \
      | sed 's/clusterIP: .*/clusterIP: ""/' \
      | kubectl --context=dr apply -f - 2>/dev/null \
      && { SYNCED=$((SYNCED+1)); } \
      || { log "  Service FAILED: ${svc}"; FAILED=$((FAILED+1)); }
  done < <(kubectl --context=primary get service -n "${NS}" \
    --no-headers -o custom-columns=':metadata.name' 2>/dev/null)

  # Sync HPA configs
  while IFS= read -r hpa; do
    kubectl --context=primary get hpa "${hpa}" -n "${NS}" -o yaml 2>/dev/null \
      | sed 's/resourceVersion: .*//' | sed 's/uid: .*//' \
      | kubectl --context=dr apply -f - 2>/dev/null \
      && { SYNCED=$((SYNCED+1)); } || { SKIPPED=$((SKIPPED+1)); }
  done < <(kubectl --context=primary get hpa -n "${NS}" \
    --no-headers -o custom-columns=':metadata.name' 2>/dev/null)
done

log ""
log "=== Sync complete ==="
log "  Synced : ${SYNCED}"
log "  Failed : ${FAILED}"
log "  Skipped: ${SKIPPED}"
[[ "${FAILED}" -eq 0 ]] && exit 0 || exit 1
