# Runbook: DR Failback — us-west-2 → us-east-1

**When:** After primary region is confirmed fully recovered
**IMPORTANT:** Failback is NEVER automatic. Human decision required.
**Decision Authority:** Engineering Director + SRE Lead agreement

---

## Failback Decision Criteria

ALL of the following must be true before initiating failback:

- [ ] Primary region confirmed stable for **minimum 30 minutes**
- [ ] Root cause of original outage identified and resolved
- [ ] Primary EKS cluster: all nodes Ready
- [ ] Primary RDS: available and accepting connections
- [ ] Primary ALB: healthy targets
- [ ] No pending AWS Health events for us-east-1
- [ ] SRE team has reviewed and approved

---

## Failback Procedure

```bash
# Step 1 — Verify primary is recovered
./scripts/validation/dr-readiness-check.sh --check-primary

# Step 2 — Initiate failback (requires typed confirmation)
./scripts/failback/failback.sh

# Step 3 — Monitor for 30 minutes post-failback
```

---

## Data Reconciliation

After promotion, the DR database (now primary in us-west-2) has writes
that the original primary (us-east-1) does not have.

Before failing back:
1. Set up replication: us-west-2 (current primary) → us-east-1 (new replica)
2. Wait for full sync (monitor replication lag)
3. Once lag < 5s, proceed with failback

**Never fail back without data sync — you will lose writes made during the DR period.**

---

## Post-Failback

After failback completes:
1. Verify traffic back in us-east-1 (check Grafana, error rate)
2. Scale DR workloads back to 0 (script handles this)
3. Re-establish DR replication: us-east-1 → us-west-2
4. File postmortem within 5 business days
5. Schedule DR test within 30 days to validate runbooks
