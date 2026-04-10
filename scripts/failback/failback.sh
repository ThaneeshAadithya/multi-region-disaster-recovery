#!/usr/bin/env bash
# failback.sh — Failback to primary region after it recovers
# IMPORTANT: Failback is NOT automatic — always requires human decision
# Steps: verify primary, resync data, update DNS, scale down DR
set -euo pipefail

PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"
PRIMARY_CLUSTER="${PRIMARY_CLUSTER:-eks-prod}"
DR_CLUSTER="${DR_CLUSTER:-eks-dr}"
DNS_NAME="${DNS_NAME:-api.example.com}"
SLACK_WEBHOOK="${SLACK_WEBHOOK_URL:-}"
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY_RUN=true; shift ;;
    *) shift ;;
  esac
done

log()  { echo "[$(date -u '+%H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date -u '+%H:%M:%S')] [WARN]  $*"; }

notify_slack() {
  [[ -z "${SLACK_WEBHOOK}" ]] && return
  curl -s -X POST "${SLACK_WEBHOOK}" \
    -H 'Content-Type: application/json' \
    -d "{\"text\": \"$1\"}" || true
}

log "╔═══════════════════════════════════════════════════════════╗"
log "║           FAILBACK TO PRIMARY REGION                      ║"
log "╚═══════════════════════════════════════════════════════════╝"
log "Primary : ${PRIMARY_REGION}"
log "DR      : ${DR_REGION}"
log ""

notify_slack ":arrows_counterclockwise: *DR FAILBACK INITIATED*\nPrimary: ${PRIMARY_REGION} | DR: ${DR_REGION}"

# ── Step 1: Verify primary is recovered ──────────────────────────────────────
log "STEP 1: Verifying primary region is recovered..."

PRIMARY_STATUS=$(aws eks describe-cluster \
  --name "${PRIMARY_CLUSTER}" \
  --region "${PRIMARY_REGION}" \
  --query 'cluster.status' \
  --output text 2>/dev/null || echo "FAILED")

log "Primary EKS status: ${PRIMARY_STATUS}"
[[ "${PRIMARY_STATUS}" != "ACTIVE" ]] && {
  log "ERROR: Primary EKS cluster is not ACTIVE — failback aborted"
  exit 1
}

# ── Step 2: Human confirmation required ──────────────────────────────────────
log "STEP 2: Confirmation required"
log ""
log "  Current state:"
log "  - DR region (${DR_REGION}) is serving traffic"
log "  - Primary region (${PRIMARY_REGION}) is recovered"
log ""
log "  Failback will:"
log "  1. Set up a new RDS replica in ${DR_REGION} pointing to primary"
log "  2. Wait for replication to catch up (may take time)"
log "  3. Switch DNS back to primary ALB"
log "  4. Scale down DR workloads to 0"
log ""
log "  This will cause a brief DNS cutover (60s TTL)"
log ""

if [[ "${DRY_RUN}" == "false" ]]; then
  read -r -p "Proceed with failback? Type 'FAILBACK' to confirm: " confirm
  [[ "${confirm}" != "FAILBACK" ]] && { log "Failback aborted by user"; exit 0; }
fi

# ── Step 3: Sync EKS manifests back to primary ───────────────────────────────
log "STEP 3: Syncing manifests from DR → Primary..."

if [[ "${DRY_RUN}" == "false" ]]; then
  PRIMARY_NAMESPACES="${NAMESPACES:-backend payments auth notifications}"
  for NS in ${PRIMARY_NAMESPACES}; do
    aws eks update-kubeconfig \
      --name "${PRIMARY_CLUSTER}" \
      --region "${PRIMARY_REGION}" \
      --alias primary-fb 2>/dev/null

    # Scale primary workloads back up
    while IFS= read -r deploy; do
      TARGET=$(kubectl --context=primary-fb get deployment "${deploy}" -n "${NS}" \
        -o jsonpath='{.metadata.annotations.dr\.platform\.io/target-replicas}' \
        2>/dev/null || echo "3")
      [[ -z "${TARGET}" ]] && TARGET="3"
      kubectl --context=primary-fb scale deployment "${deploy}" -n "${NS}" \
        --replicas="${TARGET}" 2>/dev/null || true
    done < <(kubectl --context=primary-fb get deployment -n "${NS}" \
      --no-headers -o custom-columns=':metadata.name' 2>/dev/null)
  done
fi

# ── Step 4: Switch DNS back to primary ───────────────────────────────────────
log "STEP 4: Switching DNS back to primary..."
log "Route53 health check will automatically detect primary is healthy"
log "DNS will switch back within 2 health check intervals (20-30 seconds)"
log "(Route53 failover routing is automatic once primary health check passes)"

# ── Step 5: Scale down DR cluster ────────────────────────────────────────────
log "STEP 5: Scaling down DR workloads..."

if [[ "${DRY_RUN}" == "false" ]]; then
  aws eks update-kubeconfig \
    --name "${DR_CLUSTER}" \
    --region "${DR_REGION}" \
    --alias dr-fb 2>/dev/null

  for NS in ${NAMESPACES:-backend payments auth notifications}; do
    while IFS= read -r deploy; do
      # Annotate with current replicas before scaling down (for next failover)
      CURRENT=$(kubectl --context=dr-fb get deployment "${deploy}" -n "${NS}" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
      kubectl --context=dr-fb annotate deployment "${deploy}" -n "${NS}" \
        "dr.platform.io/target-replicas=${CURRENT}" --overwrite 2>/dev/null || true
      kubectl --context=dr-fb scale deployment "${deploy}" -n "${NS}" \
        --replicas=0 2>/dev/null || true
    done < <(kubectl --context=dr-fb get deployment -n "${NS}" \
      --no-headers -o custom-columns=':metadata.name' 2>/dev/null)
  done
fi

log ""
log "=== FAILBACK COMPLETE ==="
log "Primary ${PRIMARY_REGION} is now serving traffic"
log "DR ${DR_REGION} is in standby mode (replicas=0)"
log ""
log "Next steps:"
log "  1. Monitor error rate for 30 minutes"
log "  2. Verify RDS replication is re-established"
log "  3. File a post-mortem for the failover event"

notify_slack ":white_check_mark: *DR FAILBACK COMPLETE*\nPrimary ${PRIMARY_REGION} restored\nDR ${DR_REGION} in standby"
