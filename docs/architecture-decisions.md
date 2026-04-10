# Architecture Decisions

## ADR-001: Active-Passive over Active-Active

**Decision:** Active-Passive DR (not Active-Active)

**Reasons:**
- RDS does not support active-active writes without application-level conflict resolution
- Active-Active doubles infrastructure cost at all times
- Our RTO target (< 15 min) is achievable with Active-Passive
- Reduced operational complexity — one region is always "truth"

**Trade-off:** Higher RTO than Active-Active (~15 min vs ~0s)

---

## ADR-002: Route53 TTL of 60 seconds

**Decision:** DNS TTL = 60 seconds for failover records

**Reasons:**
- Lower TTL = faster DNS propagation after health check failure
- 60s is the minimum that Route53 health checks + TTL effectively support
- Trade-off: slightly higher DNS query load (cached for only 60s)

---

## ADR-003: EKS Standby at replica=0, not turned off

**Decision:** Keep standby EKS running with workloads at replica=0

**Reasons:**
- Cluster startup time (~10-15 min) would blow our RTO budget
- Cost of running empty cluster: ~$0.10/hr (just the control plane)
- Pre-configured Karpenter + HPA means scale-up is fast
- Manifests stay synced — no deployment needed during failover

**Cost:** ~$75/month for standby cluster control plane + 1 system node

---

## ADR-004: RDS async replication (not synchronous)

**Decision:** Use async read replica, not synchronous Multi-AZ between regions

**Reasons:**
- Synchronous cross-region replication does not exist for RDS
- Aurora Global Database is the closest option — added if RPO < 1s needed
- Async replica with monitoring (< 60s lag) achieves RPO < 5 min target
- Lag > 5 min triggers alert and escalation before any failover

**Risk:** In a sudden primary failure, last 0-60s of writes may be lost

---

## ADR-005: Manual failback, automated failover

**Decision:** Failover is automated (Route53 + script). Failback is manual.

**Reasons:**
- Automated failover minimizes RTO — human in the loop adds 5-10 min
- Automated failback is dangerous — may fail back before data is synced
- Failback requires: data reconciliation, human review, approval
- False positive automatic failback could cause data loss

---

## DR Test Schedule

| Frequency | Test Type | What's Tested |
|-----------|-----------|--------------|
| Weekly | Readiness check (automated CI) | Replication lag, EKS health, Route53 |
| Monthly | Dry-run failover | Full failover script with --dry-run |
| Quarterly | Full failover test | Real failover to DR, validate, failback |
| Annually | Full DR exercise | Complete DR scenario with team rotation |
