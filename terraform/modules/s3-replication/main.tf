################################################################################
# S3 Cross-Region Replication Module
# Replicates S3 buckets from primary to DR region
# Near-real-time replication with RTC (Replication Time Control) for compliance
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

################################################################################
# IAM role for S3 replication
################################################################################

data "aws_iam_policy_document" "replication_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "replication" {
  provider           = aws.primary
  name               = "s3-cross-region-replication-${var.source_bucket_name}"
  assume_role_policy = data.aws_iam_policy_document.replication_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "replication" {
  provider = aws.primary
  name     = "s3-replication-policy"
  role     = aws_iam_role.replication.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetReplicationConfiguration", "s3:ListBucket"]
        Resource = "arn:aws:s3:::${var.source_bucket_name}"
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetObjectVersionForReplication",
          "s3:GetObjectVersionAcl",
          "s3:GetObjectVersionTagging",
          "s3:GetObjectRetention",
          "s3:GetObjectLegalHold"
        ]
        Resource = "arn:aws:s3:::${var.source_bucket_name}/*"
      },
      {
        Effect = "Allow"
        Action = [
          "s3:ReplicateObject",
          "s3:ReplicateDelete",
          "s3:ReplicateTags"
        ]
        Resource = "arn:aws:s3:::${var.destination_bucket_name}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = var.source_kms_key_arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Encrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.dr_bucket.arn
      }
    ]
  })
}

################################################################################
# KMS key for DR bucket encryption
################################################################################

resource "aws_kms_key" "dr_bucket" {
  provider                = aws.dr
  description             = "KMS key for DR S3 bucket — ${var.destination_bucket_name}"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  tags = merge(var.tags, { Name = "${var.destination_bucket_name}-kms" })
}

################################################################################
# DR destination bucket
################################################################################

resource "aws_s3_bucket" "destination" {
  provider = aws.dr
  bucket   = var.destination_bucket_name
  tags     = merge(var.tags, { Role = "dr-replica", SourceBucket = var.source_bucket_name })
}

resource "aws_s3_bucket_versioning" "destination" {
  provider = aws.dr
  bucket   = aws_s3_bucket.destination.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "destination" {
  provider = aws.dr
  bucket   = aws_s3_bucket.destination.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.dr_bucket.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "destination" {
  provider                = aws.dr
  bucket                  = aws_s3_bucket.destination.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

################################################################################
# Replication configuration on source bucket
################################################################################

resource "aws_s3_bucket_replication_configuration" "replication" {
  provider = aws.primary
  bucket   = var.source_bucket_name
  role     = aws_iam_role.replication.arn

  rule {
    id     = "cross-region-replication-${var.source_bucket_name}"
    status = "Enabled"

    # Replicate all objects
    filter {}

    delete_marker_replication { status = "Enabled" }

    destination {
      bucket        = aws_s3_bucket.destination.arn
      storage_class = "STANDARD"

      # Server-side encryption with DR region KMS key
      encryption_configuration {
        replica_kms_key_id = aws_kms_key.dr_bucket.arn
      }

      # Replication Time Control (RTC) — guarantees 99.99% of objects replicated in 15 minutes
      # Required for RPO < 15 min compliance
      replication_time {
        status = "Enabled"
        time   { minutes = 15 }
      }

      # Replication metrics for CloudWatch monitoring
      metrics {
        status = "Enabled"
        event_threshold { minutes = 15 }
      }
    }

    source_selection_criteria {
      sse_kms_encrypted_objects { status = "Enabled" }
      replica_modifications      { status = "Enabled" }
    }
  }

  depends_on = [aws_s3_bucket_versioning.destination]
}

variable "source_bucket_name"      { type = string }
variable "destination_bucket_name" { type = string }
variable "source_kms_key_arn"      { type = string }
variable "tags"                    { type = map(string); default = {} }

output "destination_bucket_id"  { value = aws_s3_bucket.destination.id }
output "destination_bucket_arn" { value = aws_s3_bucket.destination.arn }
output "dr_kms_key_arn"         { value = aws_kms_key.dr_bucket.arn }
output "replication_role_arn"   { value = aws_iam_role.replication.arn }
