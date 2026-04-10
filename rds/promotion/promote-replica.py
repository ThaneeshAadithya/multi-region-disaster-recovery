#!/usr/bin/env python3
"""
RDS Replica Promotion Script
Promotes the DR read replica to a standalone primary instance.
Called during failover — part of the automated DR procedure.

Usage:
    python3 promote-replica.py --replica-id myapp-postgres-dr-replica --region us-west-2
    python3 promote-replica.py --replica-id myapp-postgres-dr-replica --region us-west-2 --dry-run
"""
import argparse
import boto3
import json
import sys
import time
from datetime import datetime


def log(msg: str, level: str = "INFO") -> None:
    ts = datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"[{ts}] [{level}] {msg}", flush=True)


def get_replica_status(rds, replica_id: str) -> dict:
    resp = rds.describe_db_instances(DBInstanceIdentifier=replica_id)
    return resp["DBInstances"][0]


def wait_for_status(rds, replica_id: str, target_status: str, timeout_sec: int = 600) -> bool:
    log(f"Waiting for {replica_id} to reach status: {target_status}")
    start = time.time()
    while time.time() - start < timeout_sec:
        db = get_replica_status(rds, replica_id)
        current = db["DBInstanceStatus"]
        lag = db.get("StatusInfos", [{}])[0].get("Message", "N/A")
        log(f"  Status: {current} | Replication lag: {lag}")
        if current == target_status:
            return True
        time.sleep(15)
    return False


def check_replication_lag(rds, replica_id: str, region: str, max_lag_seconds: int = 300) -> float:
    """Check current replication lag via CloudWatch."""
    cw = boto3.client("cloudwatch", region_name=region)
    resp = cw.get_metric_statistics(
        Namespace="AWS/RDS",
        MetricName="ReplicaLag",
        Dimensions=[{"Name": "DBInstanceIdentifier", "Value": replica_id}],
        StartTime=datetime.utcnow().replace(second=0, microsecond=0).__class__(
            *[datetime.utcnow().replace(second=0, microsecond=0).timetuple()[:5]]
        ),
        EndTime=datetime.utcnow(),
        Period=60,
        Statistics=["Maximum"],
    )
    datapoints = resp.get("Datapoints", [])
    if not datapoints:
        log("WARNING: No replication lag data — replica may have lost sync", "WARN")
        return -1.0
    lag = max(d["Maximum"] for d in datapoints)
    return lag


def promote_replica(replica_id: str, region: str, dry_run: bool = False,
                    backup_window: str = "02:00-03:00",
                    maintenance_window: str = "sun:04:00-sun:05:00") -> bool:

    rds = boto3.client("rds", region_name=region)

    # ── Pre-promotion checks ─────────────────────────────────────────────────
    log("=== RDS Replica Promotion ===")
    log(f"Replica    : {replica_id}")
    log(f"Region     : {region}")
    log(f"Dry run    : {dry_run}")

    db = get_replica_status(rds, replica_id)
    status = db["DBInstanceStatus"]
    log(f"Current status: {status}")

    if status != "available":
        log(f"ERROR: Replica is not in 'available' state (current: {status})", "ERROR")
        return False

    # Check it's actually a replica
    if not db.get("ReadReplicaSourceDBInstanceIdentifier"):
        log("ERROR: This instance is not a read replica — cannot promote", "ERROR")
        return False

    # Check replication lag
    lag = check_replication_lag(rds, replica_id, region)
    if lag > 0:
        log(f"Replication lag: {lag:.1f}s")
        if lag > 300:
            log(f"WARNING: High replication lag ({lag:.1f}s) — data may be up to {lag:.1f}s behind primary", "WARN")
    else:
        log("Replication lag: unknown (no CloudWatch data)")

    if dry_run:
        log("DRY RUN — promotion would be triggered here")
        log("DRY RUN — would configure: backup window, maintenance window, multi-AZ")
        return True

    # ── Promote ───────────────────────────────────────────────────────────────
    log("Promoting replica to standalone primary...")
    rds.promote_read_replica(
        DBInstanceIdentifier=replica_id,
        BackupRetentionPeriod=7,
        PreferredBackupWindow=backup_window,
    )

    log("Promotion initiated. Waiting for 'available' status...")
    if not wait_for_status(rds, replica_id, "available", timeout_sec=900):
        log("ERROR: Promotion timed out after 15 minutes", "ERROR")
        return False

    # ── Post-promotion: enable Multi-AZ for HA ──────────────────────────────
    log("Promotion complete. Enabling Multi-AZ for high availability...")
    rds.modify_db_instance(
        DBInstanceIdentifier=replica_id,
        MultiAZ=True,
        PreferredMaintenanceWindow=maintenance_window,
        ApplyImmediately=True,
    )

    log("Waiting for Multi-AZ configuration...")
    time.sleep(30)    # Brief pause — Multi-AZ takes time to configure

    db = get_replica_status(rds, replica_id)
    log(f"Final status    : {db['DBInstanceStatus']}")
    log(f"Endpoint        : {db['Endpoint']['Address']}:{db['Endpoint']['Port']}")
    log(f"Multi-AZ        : {db['MultiAZ']}")
    log(f"Read replica of : {db.get('ReadReplicaSourceDBInstanceIdentifier', 'NONE — promotion successful')}")
    log("=== Promotion complete ===")
    return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Promote RDS read replica to standalone primary")
    parser.add_argument("--replica-id", required=True, help="DB instance identifier of the replica")
    parser.add_argument("--region",     required=True, help="AWS region of the replica (DR region)")
    parser.add_argument("--dry-run",    action="store_true", help="Simulate without making changes")
    parser.add_argument("--max-lag",    type=int, default=300, help="Max tolerable replication lag in seconds")
    args = parser.parse_args()

    success = promote_replica(
        replica_id=args.replica_id,
        region=args.region,
        dry_run=args.dry_run,
    )
    sys.exit(0 if success else 1)
