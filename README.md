# 🌍 multi-region-disaster-recovery

> Active-Passive DR across AWS regions — RTO < 15 minutes, RPO < 5 minutes.
> Route53 health-check failover, RDS cross-region replica promotion, S3 replication,
> EKS standby cluster sync, and tested failover + failback runbooks.

![AWS](https://img.shields.io/badge/AWS-Multi--Region-FF9900?logo=amazonaws)
![RTO](https://img.shields.io/badge/RTO-<_15_min-green)
![RPO](https://img.shields.io/badge/RPO-<_5_min-green)
![Terraform](https://img.shields.io/badge/Terraform-1.7+-623CE4?logo=terraform)
![License](https://img.shields.io/badge/License-MIT-blue)

---

## 🏗️ Architecture

```
┌──────────────────────────────────────────────────────────────────────┐
│                      NORMAL OPERATION                                │
│                                                                      │
│   us-east-1 (PRIMARY)              us-west-2 (DR / STANDBY)        │
│   ─────────────────                ──────────────────────           │
│   EKS Cluster (active)             EKS Cluster (standby, scaled=0) │
│   RDS Primary (R/W)  ─────────────► RDS Read Replica (sync)        │
│   S3 Buckets         ─────────────► S3 Replicas (CRR)              │
│   Secrets Manager    ─────────────► Secrets Manager (sync)         │
│                                                                      │
│   Route53: api.example.com → ALB us-east-1 (PRIMARY record)        │
│            Health check → ALB us-east-1/health                     │
└──────────────────────────────────────────────────────────────────────┘

                    ⚡ FAILOVER EVENT (RTO < 15 min)

┌──────────────────────────────────────────────────────────────────────┐
│                      AFTER FAILOVER                                  │
│                                                                      │
│   us-east-1 (DEGRADED)             us-west-2 (NOW PRIMARY)         │
│   ─────────────────                ──────────────────────           │
│   EKS: unreachable                 EKS: scaled up (3→10 pods)      │
│   RDS: unreachable      PROMOTE    RDS: promoted to Primary (R/W)  │
│   S3: replicating ───────────────► S3: serving reads               │
│                                                                      │
│   Route53: health check FAILS on us-east-1                         │
│            AUTOMATICALLY routes → ALB us-west-2 (FAILOVER record)  │
│            TTL: 60s (DNS propagation window)                        │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 📊 DR Objectives

| Metric | Target | How Achieved |
|--------|--------|-------------|
| **RTO** (Recovery Time) | < 15 min | Route53 auto-failover (30-60s) + EKS scale-up (2-3 min) + RDS promote (5-10 min) |
| **RPO** (Recovery Point) | < 5 min | RDS async replication lag monitored + S3 CRR near-real-time |
| **DNS Failover** | < 60s | Route53 health checks every 10s, failover on 2 consecutive failures |
| **DB Promotion** | < 10 min | Automated via Lambda + manual via script |
| **EKS Ready** | < 5 min | Standby cluster pre-warmed, HPA pre-configured |

---

## 📁 Repository Structure

```
multi-region-disaster-recovery/
├── terraform/
│   ├── modules/
│   │   ├── route53-failover/    # Health checks + failover DNS records
│   │   ├── rds-cross-region/    # Cross-region read replica + KMS
│   │   ├── s3-replication/      # CRR replication rules + IAM
│   │   └── eks-standby/         # Standby cluster Terraform
│   └── environments/
│       ├── primary/             # us-east-1 infrastructure
│       └── dr/                  # us-west-2 DR infrastructure
├── route53/
│   ├── health-checks/           # ALB + RDS health check configs
│   └── failover-records/        # Primary + secondary DNS records
├── rds/
│   ├── promotion/               # RDS promotion scripts + Lambda
│   └── replication-monitor/     # Lag monitoring + alerting
├── eks/
│   ├── sync/                    # Sync manifests from primary to standby
│   └── standby/                 # Standby cluster configs
├── s3/
│   └── replication/             # Replication rules + monitoring
├── scripts/
│   ├── failover/                # Automated failover orchestration
│   ├── failback/                # Failback to primary procedures
│   └── validation/              # DR validation and health checks
├── runbooks/                    # Step-by-step failover + failback guides
├── monitoring/
│   ├── dashboards/              # DR status Grafana dashboard
│   └── alerts/                  # Replication lag + health check alerts
└── docs/                        # Architecture decisions + DR test results
```

---

## 🚀 Quick Start

```bash
# 1. Deploy primary infrastructure
cd terraform/environments/primary && terraform init && terraform apply

# 2. Deploy DR infrastructure
cd terraform/environments/dr     && terraform init && terraform apply

# 3. Validate DR readiness
./scripts/validation/dr-readiness-check.sh

# 4. Run a DR test (non-destructive)
./scripts/validation/dr-test.sh --dry-run

# 5. Trigger failover (when needed)
./scripts/failover/failover.sh --region us-west-2 --reason "primary region outage"
```

---

## 🔥 Emergency Failover (30-second version)

```bash
# Full automated failover — triggers DNS, promotes RDS, scales EKS
./scripts/failover/failover.sh \
  --target-region us-west-2 \
  --reason "us-east-1 region outage" \
  --notify-slack

# Monitor progress
./scripts/validation/failover-status.sh
```

## 📄 License  MIT
