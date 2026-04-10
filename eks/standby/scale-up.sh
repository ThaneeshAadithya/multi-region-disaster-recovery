#!/usr/bin/env bash
# scale-up.sh — Scale all workloads in the DR EKS cluster to production replicas
# Called during failover after RDS is promoted
set -euo pipefail

DR_CLUSTER="${DR_CLUSTER:-eks-dr}"
DR_REGION="${DR_REGION:-us-west-2}"
NAMESPACES="${NAMESPACES:-backend payments auth notifications}"
PRIMARY_MIN_REPLICAS="${PRIMARY_MIN_REPLICAS:-3}"

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }

log "==> Scaling up DR EKS cluster: ${DR_CLUSTER}"

aws eks update-kubeconfig \
  --name "${DR_CLUSTER}" \
  --region "${DR_REGION}" \
  --alias dr 2>/dev/null

for NS in ${NAMESPACES}; do
  log "-- Scaling namespace: ${NS}"

  # Get all deployments currently at 0
  while IFS= read -r deploy; do
    CURRENT=$(kubectl --context=dr get deployment "${deploy}" -n "${NS}" \
      -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")

    if [[ "${CURRENT}" -eq 0 ]]; then
      # Use annotation if set, otherwise default
      TARGET=$(kubectl --context=dr get deployment "${deploy}" -n "${NS}" \
        -o jsonpath='{.metadata.annotations.dr\.platform\.io/target-replicas}' \
        2>/dev/null || echo "${PRIMARY_MIN_REPLICAS}")

      [[ -z "${TARGET}" ]] && TARGET="${PRIMARY_MIN_REPLICAS}"

      log "  Scaling ${deploy}: 0 → ${TARGET}"
      kubectl --context=dr scale deployment "${deploy}" \
        -n "${NS}" --replicas="${TARGET}"
    else
      log "  ${deploy}: already at ${CURRENT} replicas — skipping"
    fi
  done < <(kubectl --context=dr get deployment -n "${NS}" \
    --no-headers -o custom-columns=':metadata.name' 2>/dev/null)

  # Wait for rollout
  log "  Waiting for rollouts in ${NS}..."
  kubectl --context=dr rollout status \
    deployment --namespace="${NS}" --timeout=300s 2>/dev/null || true
done

log ""
log "==> DR cluster scale-up complete"
log "    Verify: kubectl --context=dr get pods -A | grep -v Completed"
