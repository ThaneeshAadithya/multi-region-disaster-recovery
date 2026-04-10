# Runbook: DR Failover — us-east-1 → us-west-2

**Severity:** P0
**RTO Target:** < 15 minutes
**Decision Authority:** Engineering Director or above

---

## When to Invoke This Runbook

| Condition | Action |
|-----------|--------|
| us-east-1 complete region outage (AWS Health) | IMMEDIATE failover |
| EKS control plane unreachable > 10 minutes | Failover after leadership approval |
| RDS primary corrupted / unrecoverable | Failover + RDS team engagement |
| Planned DR test | Use `--dry-run` flag |

---

## Pre-Failover Checklist (2 minutes)

- [ ] Confirm primary region is actually degraded (not just your VPN)
- [ ] Check AWS Health Dashboard for us-east-1 events
- [ ] Verify DR readiness: `./scripts/validation/dr-readiness-check.sh`
- [ ] Confirm RDS replica lag < 5 minutes: check CloudWatch or Grafana DR dashboard
- [ ] Get engineering director approval (P0 only — do not wait for approval if full outage)
- [ ] Open war room: `#incident-response`
- [ ] Notify Slack: `@channel DR failover initiating — us-east-1 outage confirmed`

---

## Automated Failover (Recommended)

```bash
# Full automated failover — handles DNS, RDS, EKS in sequence
./scripts/failover/failover.sh \
  --target-region us-west-2 \
  --reason "us-east-1 region outage — AWS Health event EVT-XXXXXXX" \
  --notify-slack

# Estimated completion: 10-15 minutes
# Watch progress: ./scripts/validation/failover-status.sh
```

---

## Manual Failover Steps (if automated fails)

### Step 1 — RDS Promotion (5-10 min)
```bash
python3 rds/promotion/promote-replica.py \
  --replica-id myapp-postgres-dr-replica \
  --region us-west-2

# Verify promotion
aws rds describe-db-instances \
  --db-instance-identifier myapp-postgres-dr-replica \
  --region us-west-2 \
  --query 'DBInstances[0].{Status:DBInstanceStatus,Endpoint:Endpoint.Address,Source:ReadReplicaSourceDBInstanceIdentifier}'
```

### Step 2 — Update Database Secrets (2 min)
```bash
NEW_ENDPOINT=$(aws rds describe-db-instances \
  --db-instance-identifier myapp-postgres-dr-replica \
  --region us-west-2 \
  --query 'DBInstances[0].Endpoint.Address' \
  --output text)

# Update secret in DR region
aws secretsmanager update-secret \
  --secret-id prod/myapp/database/primary \
  --region us-west-2 \
  --secret-string "{\"host\": \"${NEW_ENDPOINT}\", \"port\": 5432, \"dbname\": \"myapp\"}"
```

### Step 3 — Scale Up EKS Workloads (3-5 min)
```bash
./eks/standby/scale-up.sh

# Verify pods are running
kubectl --context=dr get pods -A | grep -v "kube-system\|Completed"
```

### Step 4 — DNS Failover (automatic, but verify)
```bash
# Route53 automatically fails over when health check fails
# Verify current DNS resolution:
dig api.example.com +short

# Force DNS check (should now point to us-west-2 ALB)
aws route53 get-health-check-status \
  --health-check-id HEALTH_CHECK_ID \
  --query 'HealthCheckObservations[*].StatusReport'
```

### Step 5 — Validate DR is Serving
```bash
# Health check via DR endpoint
curl -sv https://api.example.com/health

# Check error rate in Grafana DR dashboard
# Target: < 1% error rate within 5 minutes of failover
```

---

## Communication Templates

### Internal (immediately after decision)
```
🚨 P0 INCIDENT — DR FAILOVER IN PROGRESS
Service: All production APIs
Action: Failing over from us-east-1 → us-west-2
ETA: ~15 minutes
IC: @[name] | War room: [link]
```

### Status Page Update
```
We are experiencing issues with our infrastructure in us-east-1.
We have initiated our disaster recovery procedures and are
failing over to our secondary region. Service disruption is
expected to last approximately 15 minutes.
```

### Resolution
```
✅ DR FAILOVER COMPLETE
All traffic is now routed to us-west-2.
Service is restored. Monitoring closely.
A full postmortem will be published within 5 business days.
```

---

## Post-Failover Monitoring (first 30 minutes)

```bash
# Watch error rate every 5 minutes
while true; do
  echo "$(date -u): $(curl -s -o /dev/null -w '%{http_code}' https://api.example.com/health)"
  sleep 60
done
```

Check in Grafana: `https://grafana.example.com/d/dr-status`

- Error rate: should be < 1% within 5 min of failover
- Latency: may be 20-30% higher (cross-region users) — acceptable
- RDS connections: should normalize within 2-3 minutes

---

## Escalation

| Time | Condition | Action |
|------|-----------|--------|
| +5 min | RDS promotion not complete | Check CloudWatch RDS events, engage AWS Support |
| +10 min | EKS pods not starting | Check pod events: `kubectl describe pod` |
| +15 min | DNS still pointing to primary | Manually update Route53 record |
| +20 min | Service not restored | P0 escalation to CTO + AWS Support P1 |
