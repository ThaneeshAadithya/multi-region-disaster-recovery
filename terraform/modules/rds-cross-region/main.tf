################################################################################
# RDS Cross-Region Replication Module
# Creates a read replica in the DR region with KMS cross-region key
# Replica is promoted to standalone primary during failover
################################################################################

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
      configuration_aliases = [aws.primary, aws.dr]
    }
  }
}

data "aws_caller_identity" "current" { provider = aws.primary }

################################################################################
# KMS key in DR region — required for encrypted cross-region replica
################################################################################

resource "aws_kms_key" "dr_replica" {
  provider = aws.dr

  description             = "KMS key for RDS cross-region replica — ${var.db_identifier}"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  multi_region            = false

  tags = merge(var.tags, { Name = "${var.db_identifier}-dr-kms" })
}

resource "aws_kms_alias" "dr_replica" {
  provider      = aws.dr
  name          = "alias/rds/${var.db_identifier}-dr"
  target_key_id = aws_kms_key.dr_replica.key_id
}

################################################################################
# Cross-region read replica
################################################################################

resource "aws_db_instance" "replica" {
  provider = aws.dr

  identifier = "${var.db_identifier}-dr-replica"

  # Source is the primary DB ARN in us-east-1
  replicate_source_db = var.primary_db_arn

  instance_class    = var.replica_instance_class
  publicly_accessible = false
  multi_az          = false    # Standby replica — single AZ to save cost
                               # Promoted to multi-AZ during failover

  # Storage
  storage_encrypted = true
  kms_key_id        = aws_kms_key.dr_replica.arn

  # Performance
  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.dr_replica.arn

  # Network
  db_subnet_group_name   = var.dr_subnet_group_name
  vpc_security_group_ids = var.dr_security_group_ids

  # Backups — replicas don't take automated backups
  backup_retention_period = 0
  skip_final_snapshot     = true    # Skip on destroy — replica only

  # Enhanced monitoring
  monitoring_interval = 60
  monitoring_role_arn = var.monitoring_role_arn

  # Parameter group — must match primary
  parameter_group_name = var.parameter_group_name

  # Auto minor version upgrades
  auto_minor_version_upgrade = true

  # Deletion protection — disable only for planned decommission
  deletion_protection = var.environment == "prod" ? true : false

  tags = merge(var.tags, {
    Name        = "${var.db_identifier}-dr-replica"
    Role        = "dr-replica"
    PrimaryARN  = var.primary_db_arn
    Environment = var.environment
  })

  lifecycle {
    # Don't destroy the replica if it's been promoted (it's now a primary)
    ignore_changes = [replicate_source_db]
  }
}

################################################################################
# CloudWatch alarms — replication lag monitoring
################################################################################

resource "aws_cloudwatch_metric_alarm" "replica_lag" {
  provider = aws.dr

  alarm_name          = "${var.db_identifier}-dr-replica-lag"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "ReplicaLag"
  namespace           = "AWS/RDS"
  period              = 60
  statistic           = "Maximum"
  threshold           = var.max_replica_lag_seconds
  alarm_description   = "RDS cross-region replica lag exceeds ${var.max_replica_lag_seconds}s — RPO at risk"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.replica.identifier
  }

  alarm_actions = [var.dr_sns_topic_arn]
  ok_actions    = [var.dr_sns_topic_arn]

  tags = var.tags
}

resource "aws_cloudwatch_metric_alarm" "replica_connection_failed" {
  provider = aws.dr

  alarm_name          = "${var.db_identifier}-dr-replica-connection-failed"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 5
  metric_name         = "DatabaseConnections"
  namespace           = "AWS/RDS"
  period              = 60
  statistic           = "Sum"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_description   = "No connections to DR replica — replication may be broken"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.replica.identifier
  }

  alarm_actions = [var.dr_sns_topic_arn]
  tags          = var.tags
}
