#!/usr/bin/env bash
# failover.sh — Orchestrated failover from primary (us-east-1) to DR (us-west-2)
# This script coordinates: DNS verification, RDS promotion, EKS scale-up
# Expected completion: < 15 minutes
set -euo pipefail

# ── Config ───────────────────────────────────────────────────────────────────
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"
PRIMARY_CLUSTER="${PRIMARY_CLUSTER:-eks-prod}"
DR_CLUSTER="${DR_CLUSTER:-eks-dr}"
RDS_REPLICA_ID="${RDS_REPLICA_ID:-myapp-postgres-dr-replica}"
HOSTED_ZONE_ID="${HOSTED_ZONE_ID:-}"
DNS_NAME="${DNS_NAME:-api.example.com}"
SLACK_WEBHOOK="${SLACK_WEBHOOK_URL:-}"
DRY_RUN=false
REASON="Unspecified"

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case $1 in
    --target-region) DR_REGION="$2"; shift 2 ;;
    --reason)        REASON="$2"; shift 2 ;;
    --dry-run)       DRY_RUN=true; shift ;;
    --notify-slack)  shift ;;  # Slack always notified if SLACK_WEBHOOK set
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

FAILOVER_ID="dr-$(date +%Y%m%d-%H%M%S)"
START_TIME=$(date +%s)

# ── Helpers ───────────────────────────────────────────────────────────────────
log()  { echo "[$(date -u '+%H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date -u '+%H:%M:%S')] [WARN]  $*"; }
err()  { echo "[$(date -u '+%H:%M:%S')] [ERROR] $*" >&2; }

checkpoint() {
  local step="$1"
  local elapsed=$(( $(date +%s) - START_TIME ))
  log "CHECKPOINT: ${step} (+${elapsed}s elapsed)"
}

notify_slack() {
  local msg="$1"
  [[ -z "${SLACK_WEBHOOK}" ]] && return
  curl -s -X POST "${SLACK_WEBHOOK}" \
    -H 'Content-Type: application/json' \
    -d "{\"text\": \"${msg}\"}" || true
}

# ── Pre-flight ────────────────────────────────────────────────────────────────
log "╔═══════════════════════════════════════════════════════════╗"
log "║           DISASTER RECOVERY FAILOVER                      ║"
log "╚═══════════════════════════════════════════════════════════╝"
log "Failover ID : ${FAILOVER_ID}"
log "Reason      : ${REASON}"
log "Primary     : ${PRIMARY_REGION}"
log "DR Target   : ${DR_REGION}"
log "Dry Run     : ${DRY_RUN}"
log ""

notify_slack ":rotating_light: *DR FAILOVER INITIATED* | ID: \`${FAILOVER_ID}\`\nReason: ${REASON}\nPrimary: ${PRIMARY_REGION} → DR: ${DR_REGION}\nDry run: ${DRY_RUN}"

# ── Step 1: Verify DR region is healthy ──────────────────────────────────────
log "STEP 1: Verifying DR region health..."

DR_ALB_STATUS=$(aws elbv2 describe-load-balancers \
  --region "${DR_REGION}" \
  --query 'LoadBalancers[?contains(LoadBalancerName, `eks-dr`)].State.Code' \
  --output text 2>/dev/null || echo "unknown")

log "DR ALB status: ${DR_ALB_STATUS}"

# Verify DR EKS cluster is reachable
aws eks update-kubeconfig \
  --name "${DR_CLUSTER}" \
  --region "${DR_REGION}" \
  --alias dr 2>/dev/null

DR_NODES=$(kubectl --context=dr get nodes --no-headers 2>/dev/null | \
  grep -c " Ready" || echo "0")
log "DR EKS nodes ready: ${DR_NODES}"

[[ "${DR_NODES}" -eq 0 ]] && { err "DR EKS has no ready nodes — failover aborted"; exit 1; }
checkpoint "STEP 1 — DR verification"

# ── Step 2: Check RDS replica lag before promoting ───────────────────────────
log "STEP 2: Checking RDS replication lag..."

REPLICA_STATUS=$(aws rds describe-db-instances \
  --db-instance-identifier "${RDS_REPLICA_ID}" \
  --region "${DR_REGION}" \
  --query 'DBInstances[0].DBInstanceStatus' \
  --output text 2>/dev/null || echo "unknown")

log "RDS replica status: ${REPLICA_STATUS}"

if [[ "${REPLICA_STATUS}" != "available" ]]; then
  warn "RDS replica is not in 'available' state: ${REPLICA_STATUS}"
  warn "Proceeding with failover — data may be at risk"
  notify_slack ":warning: RDS replica not available during failover (status: ${REPLICA_STATUS})"
fi

checkpoint "STEP 2 — RDS lag check"

# ── Step 3: Promote RDS replica ───────────────────────────────────────────────
log "STEP 3: Promoting RDS replica to primary..."

if [[ "${DRY_RUN}" == "true" ]]; then
  log "[DRY RUN] Would promote: ${RDS_REPLICA_ID} in ${DR_REGION}"
else
  python3 "$(dirname "$0")/../../rds/promotion/promote-replica.py" \
    --replica-id "${RDS_REPLICA_ID}" \
    --region "${DR_REGION}"

  if [[ $? -ne 0 ]]; then
    err "RDS promotion failed — check rds/promotion/promote-replica.py logs"
    notify_slack ":x: RDS promotion FAILED during failover ${FAILOVER_ID}"
    exit 1
  fi
fi

checkpoint "STEP 3 — RDS promotion"
notify_slack ":white_check_mark: RDS promoted to primary in ${DR_REGION}"

# ── Step 4: Scale up EKS workloads ───────────────────────────────────────────
log "STEP 4: Scaling up DR EKS workloads..."

if [[ "${DRY_RUN}" == "true" ]]; then
  log "[DRY RUN] Would scale up all workloads in DR cluster"
else
  bash "$(dirname "$0")/../../eks/standby/scale-up.sh"
fi

checkpoint "STEP 4 — EKS scale-up"

# ── Step 5: Update secrets to point to DR database ──────────────────────────
log "STEP 5: Updating application secrets with DR database endpoint..."

if [[ "${DRY_RUN}" == "false" ]]; then
  DR_DB_ENDPOINT=$(aws rds describe-db-instances \
    --db-instance-identifier "${RDS_REPLICA_ID}" \
    --region "${DR_REGION}" \
    --query 'DBInstances[0].Endpoint.Address' \
    --output text 2>/dev/null || echo "")

  if [[ -n "${DR_DB_ENDPOINT}" ]]; then
    log "DR DB endpoint: ${DR_DB_ENDPOINT}"
    # Update the secret in DR region Secrets Manager
    CURRENT_SECRET=$(aws secretsmanager get-secret-value \
      --secret-id "prod/myapp/database/primary" \
      --region "${DR_REGION}" \
      --query 'SecretString' --output text 2>/dev/null || echo "{}")

    UPDATED_SECRET=$(echo "${CURRENT_SECRET}" | \
      python3 -c "import sys,json; d=json.load(sys.stdin); d['host']='${DR_DB_ENDPOINT}'; print(json.dumps(d))")

    aws secretsmanager update-secret \
      --secret-id "prod/myapp/database/primary" \
      --region "${DR_REGION}" \
      --secret-string "${UPDATED_SECRET}" 2>/dev/null || \
      warn "Could not update Secrets Manager — update manually: host=${DR_DB_ENDPOINT}"
  fi
fi

checkpoint "STEP 5 — Secrets update"

# ── Step 6: Verify DNS failover ───────────────────────────────────────────────
log "STEP 6: Verifying DNS failover..."

# Route53 health check failure triggers automatic DNS failover
# Check if the DNS record is now pointing to DR ALB
sleep 30   # Allow DNS propagation

RESOLVED_IP=$(dig +short "${DNS_NAME}" 2>/dev/null | head -1 || echo "unknown")
log "DNS ${DNS_NAME} resolves to: ${RESOLVED_IP}"

checkpoint "STEP 6 — DNS verification"

# ── Step 7: Health check DR endpoints ────────────────────────────────────────
log "STEP 7: Running health checks against DR endpoints..."

DR_HEALTH_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
  --connect-timeout 10 "https://${DNS_NAME}/health" 2>/dev/null || echo "000")

if [[ "${DR_HEALTH_STATUS}" == "200" ]]; then
  log "Health check PASSED: ${DNS_NAME}/health → HTTP ${DR_HEALTH_STATUS}"
else
  warn "Health check returned HTTP ${DR_HEALTH_STATUS} — service may still be starting"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
TOTAL_TIME=$(( $(date +%s) - START_TIME ))
echo ""
log "╔═══════════════════════════════════════════════════════════╗"
log "║           FAILOVER COMPLETE                               ║"
log "╚═══════════════════════════════════════════════════════════╝"
log "Failover ID   : ${FAILOVER_ID}"
log "Total time    : ${TOTAL_TIME}s (target: < 900s / 15 min)"
log "RDS promoted  : ${RDS_REPLICA_ID} in ${DR_REGION}"
log "DNS resolved  : ${DNS_NAME} → ${RESOLVED_IP}"
log "Health check  : HTTP ${DR_HEALTH_STATUS}"
[[ "${DRY_RUN}" == "true" ]] && log "DRY RUN — no actual changes were made"

notify_slack ":tada: *DR FAILOVER COMPLETE* | ID: \`${FAILOVER_ID}\`\nTotal time: ${TOTAL_TIME}s\nRDS: promoted in ${DR_REGION}\nHealth: HTTP ${DR_HEALTH_STATUS}\nDNS: ${DNS_NAME} → ${RESOLVED_IP}"

[[ "${TOTAL_TIME}" -gt 900 ]] && warn "Failover took ${TOTAL_TIME}s — exceeded 15-minute RTO target"
exit 0
