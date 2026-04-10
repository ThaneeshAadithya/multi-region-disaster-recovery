#!/usr/bin/env python3
"""
RDS Replication Lag Monitor
Continuously monitors cross-region replica lag and reports to CloudWatch.
Run as a Lambda or long-running process.
"""
import boto3
import json
import os
import time
from datetime import datetime


REPLICA_ID  = os.environ.get("REPLICA_ID", "myapp-postgres-dr-replica")
DR_REGION   = os.environ.get("DR_REGION", "us-west-2")
MAX_LAG_SEC = int(os.environ.get("MAX_LAG_SECONDS", "60"))
SLACK_URL   = os.environ.get("SLACK_WEBHOOK_URL", "")


def get_replica_lag(replica_id: str, region: str) -> float:
    rds = boto3.client("rds", region_name=region)
    resp = rds.describe_db_instances(DBInstanceIdentifier=replica_id)
    db   = resp["DBInstances"][0]
    for info in db.get("StatusInfos", []):
        if info.get("StatusType") == "read replication":
            try:
                return float(info.get("Message", "0").split()[0])
            except (ValueError, IndexError):
                pass
    return 0.0


def put_metric(lag: float, region: str) -> None:
    cw = boto3.client("cloudwatch", region_name=region)
    cw.put_metric_data(
        Namespace="DR/Replication",
        MetricData=[{
            "MetricName": "ReplicaLagSeconds",
            "Dimensions": [{"Name": "DBInstanceIdentifier", "Value": REPLICA_ID}],
            "Value": lag,
            "Unit": "Seconds",
            "Timestamp": datetime.utcnow(),
        }]
    )


def alert_slack(lag: float) -> None:
    if not SLACK_URL:
        return
    import urllib.request
    msg = json.dumps({
        "text": f":rotating_light: *RDS Replication Lag Alert*\n"
                f"Replica: `{REPLICA_ID}`\n"
                f"Current lag: *{lag:.1f}s* (threshold: {MAX_LAG_SEC}s)\n"
                f"RPO may be at risk!"
    })
    req = urllib.request.Request(SLACK_URL, data=msg.encode(), method="POST",
                                  headers={"Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=5)


# Lambda handler
def lambda_handler(event: dict, context) -> dict:
    lag = get_replica_lag(REPLICA_ID, DR_REGION)
    put_metric(lag, DR_REGION)
    print(f"Replica lag: {lag:.1f}s (threshold: {MAX_LAG_SEC}s)")
    if lag > MAX_LAG_SEC:
        print(f"WARNING: Lag {lag:.1f}s exceeds threshold {MAX_LAG_SEC}s")
        alert_slack(lag)
    return {"lag_seconds": lag, "threshold": MAX_LAG_SEC, "ok": lag <= MAX_LAG_SEC}


if __name__ == "__main__":
    while True:
        result = lambda_handler({}, None)
        print(json.dumps(result))
        time.sleep(60)
