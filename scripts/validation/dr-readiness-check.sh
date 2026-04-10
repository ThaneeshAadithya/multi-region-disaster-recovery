#!/usr/bin/env bash
# dr-readiness-check.sh — Validate DR readiness before an incident
# Run weekly and after any infrastructure changes
# Checks every component of the DR stack without making any changes
set -euo pipefail

PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"
DR_CLUSTER="${DR_CLUSTER:-eks-dr}"
RDS_REPLICA_ID="${RDS_REPLICA_ID:-myapp-postgres-dr-replica}"
DNS_NAME="${DNS_NAME:-api.example.com}"
MAX_LAG_SECONDS=300

PASS=0; WARN=0; FAIL=0

ok()   { echo "  ✅ $1"; PASS=$((PASS+1)); }
warn() { echo "  ⚠️  $1"; WARN=$((WARN+1)); }
fail() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║           DR READINESS CHECK                                ║"
echo "║           $(date -u '+%Y-%m-%d %H:%M UTC')                         ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# ── 1. Route53 Health Checks ────────────────────────────────────────────────
echo "── Route53 Health Checks ───────────────────────────────────────"

HC_STATUS=$(aws route53 list-health-checks \
  --query 'HealthChecks[*].{ID:Id,Status:HealthCheckConfig.FullyQualifiedDomainName}' \
  --output json 2>/dev/null || echo "[]")

PRIMARY_HC=$(aws route53 list-health-checks \
  --query 'HealthChecks[?contains(HealthCheckConfig.FullyQualifiedDomainName, `primary`)].Id' \
  --output text 2>/dev/null || echo "")

if [[ -n "${PRIMARY_HC}" ]]; then
  STATUS=$(aws route53 get-health-check-status \
    --health-check-id "${PRIMARY_HC}" \
    --query 'HealthCheckObservations[0].StatusReport.Status' \
    --output text 2>/dev/null || echo "unknown")
  [[ "${STATUS}" == *"Success"* ]] && ok "Primary health check: PASSING" || warn "Primary health check: ${STATUS}"
else
  warn "No primary Route53 health checks found — configure route53/health-checks/"
fi

# Check DNS TTL (high TTL = slow failover)
TTL=$(dig +short "${DNS_NAME}" | head -1 2>/dev/null || echo "")
if [[ -n "${TTL}" ]]; then
  ok "DNS resolution for ${DNS_NAME}: active"
else
  warn "Cannot resolve ${DNS_NAME} — check hosted zone config"
fi

echo ""

# ── 2. RDS Cross-Region Replica ─────────────────────────────────────────────
echo "── RDS Replica Status ──────────────────────────────────────────"

REPLICA_INFO=$(aws rds describe-db-instances \
  --db-instance-identifier "${RDS_REPLICA_ID}" \
  --region "${DR_REGION}" \
  --query 'DBInstances[0].{Status:DBInstanceStatus,Class:DBInstanceClass,AZ:AvailabilityZone,Source:ReadReplicaSourceDBInstanceIdentifier}' \
  --output json 2>/dev/null || echo "{}")

REPLICA_STATUS=$(echo "${REPLICA_INFO}" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('Status','unknown'))" 2>/dev/null || echo "unknown")
REPLICA_SOURCE=$(echo "${REPLICA_INFO}" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('Source',''))" 2>/dev/null || echo "")

if [[ "${REPLICA_STATUS}" == "available" ]]; then
  ok "RDS replica status: available (${DR_REGION})"
else
  fail "RDS replica status: ${REPLICA_STATUS}"
fi

[[ -n "${REPLICA_SOURCE}" ]] && ok "RDS replica source: ${REPLICA_SOURCE}" || \
  warn "RDS replica source not set — replica may have already been promoted"

# Check replication lag
REPLICA_LAG=$(aws cloudwatch get-metric-statistics \
  --namespace AWS/RDS \
  --metric-name ReplicaLag \
  --dimensions Name=DBInstanceIdentifier,Value="${RDS_REPLICA_ID}" \
  --start-time "$(date -u -d '5 minutes ago' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v-5M '+%Y-%m-%dT%H:%M:%SZ')" \
  --end-time "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
  --period 300 \
  --statistics Maximum \
  --region "${DR_REGION}" \
  --query 'Datapoints[0].Maximum' \
  --output text 2>/dev/null || echo "None")

if [[ "${REPLICA_LAG}" != "None" && "${REPLICA_LAG}" != "null" ]]; then
  LAG_INT=$(echo "${REPLICA_LAG}" | cut -d'.' -f1)
  [[ "${LAG_INT}" -lt "${MAX_LAG_SECONDS}" ]] && \
    ok "RDS replication lag: ${LAG_INT}s (threshold: ${MAX_LAG_SECONDS}s)" || \
    fail "RDS replication lag: ${LAG_INT}s EXCEEDS threshold ${MAX_LAG_SECONDS}s"
else
  warn "RDS replication lag: no data available (check CloudWatch)"
fi

echo ""

# ── 3. DR EKS Cluster ────────────────────────────────────────────────────────
echo "── EKS Standby Cluster ─────────────────────────────────────────"

EKS_STATUS=$(aws eks describe-cluster \
  --name "${DR_CLUSTER}" \
  --region "${DR_REGION}" \
  --query 'cluster.status' \
  --output text 2>/dev/null || echo "UNKNOWN")

[[ "${EKS_STATUS}" == "ACTIVE" ]] && ok "DR EKS cluster: ACTIVE" || fail "DR EKS cluster: ${EKS_STATUS}"

aws eks update-kubeconfig \
  --name "${DR_CLUSTER}" \
  --region "${DR_REGION}" \
  --alias dr-check 2>/dev/null || true

DR_NODES=$(kubectl --context=dr-check get nodes --no-headers 2>/dev/null | grep -c " Ready" || echo "0")
[[ "${DR_NODES}" -gt 0 ]] && ok "DR cluster has ${DR_NODES} ready node(s)" || fail "DR cluster has NO ready nodes"

# Check workloads are at 0 replicas (standby mode)
RUNNING_PODS=$(kubectl --context=dr-check get pods -A --no-headers 2>/dev/null | \
  grep -v "kube-system\|karpenter\|monitoring\|Running 0/" | grep -c Running || echo "0")
[[ "${RUNNING_PODS}" -eq 0 ]] && ok "DR workloads at standby (replicas=0)" || \
  warn "DR has ${RUNNING_PODS} non-system running pods — expected 0 in standby"

echo ""

# ── 4. S3 Replication ────────────────────────────────────────────────────────
echo "── S3 Cross-Region Replication ─────────────────────────────────"

REPLICATION_RULES=$(aws s3api get-bucket-replication \
  --bucket "myapp-data-$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
  --query 'ReplicationConfiguration.Rules[?Status==`Enabled`]' \
  --output json 2>/dev/null || echo "[]")

RULE_COUNT=$(echo "${REPLICATION_RULES}" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")
[[ "${RULE_COUNT}" -gt 0 ]] && ok "S3 replication rules active: ${RULE_COUNT}" || warn "No active S3 replication rules found"

echo ""

# ── 5. Secrets Manager sync ─────────────────────────────────────────────────
echo "── Secrets Manager ─────────────────────────────────────────────"

PRIMARY_SECRETS=$(aws secretsmanager list-secrets \
  --region "${PRIMARY_REGION}" \
  --query 'SecretList[*].Name' \
  --output json 2>/dev/null | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" || echo "0")

DR_SECRETS=$(aws secretsmanager list-secrets \
  --region "${DR_REGION}" \
  --query 'SecretList[*].Name' \
  --output json 2>/dev/null | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" || echo "0")

[[ "${DR_SECRETS}" -ge "${PRIMARY_SECRETS}" ]] && \
  ok "Secrets: Primary=${PRIMARY_SECRETS} DR=${DR_SECRETS}" || \
  warn "Secrets mismatch: Primary=${PRIMARY_SECRETS} DR=${DR_SECRETS} — some secrets may not be in DR"

echo ""

# ── Summary ───────────────────────────────────────────────────────────────────
echo "════════════════════════════════════════════════════════════════"
echo "  PASS: ${PASS}  |  WARN: ${WARN}  |  FAIL: ${FAIL}"
SCORE=$((PASS * 100 / (PASS + WARN + FAIL + 1)))
echo "  DR Readiness Score: ${SCORE}%"
echo "════════════════════════════════════════════════════════════════"

if [[ "${FAIL}" -gt 0 ]]; then
  echo "  ⚠️  CRITICAL: DR is NOT ready — fix failures before any incident"
  exit 1
elif [[ "${WARN}" -gt 0 ]]; then
  echo "  ℹ️  DR is MOSTLY ready — review warnings"
  exit 0
else
  echo "  ✅ DR is READY — all checks passed"
  exit 0
fi
