################################################################################
# Primary Region Infrastructure — us-east-1
################################################################################
terraform {
  required_version = ">= 1.7.0"
  required_providers {
    aws = { source = "hashicorp/aws"; version = ">= 5.0" }
  }
  backend "s3" {}
}

provider "aws" {
  region = "us-east-1"
  default_tags { tags = local.tags }
}

provider "aws" {
  alias  = "dr"
  region = "us-west-2"
  default_tags { tags = local.tags }
}

data "aws_caller_identity" "current" {}

locals {
  env    = "prod"
  region = "us-east-1"
  tags = {
    Environment = local.env
    ManagedBy   = "terraform"
    Owner       = "platform-team"
    DR          = "primary"
  }
}

################################################################################
# SNS topic — DR alerts
################################################################################

resource "aws_sns_topic" "dr_alerts" {
  name              = "dr-alerts-primary"
  kms_master_key_id = "alias/aws/sns"
  tags              = local.tags
}

################################################################################
# Route53 failover — api.example.com
################################################################################

module "api_failover" {
  source = "../../modules/route53-failover"

  service_name             = "api"
  dns_name                 = "api.example.com"
  hosted_zone_id           = var.hosted_zone_id
  private_hosted_zone_id   = var.private_hosted_zone_id
  health_check_path        = "/health"
  primary_alb_dns          = var.primary_alb_dns
  primary_alb_zone_id      = var.primary_alb_zone_id
  secondary_alb_dns        = var.dr_alb_dns
  secondary_alb_zone_id    = var.dr_alb_zone_id
  sns_topic_arn            = aws_sns_topic.dr_alerts.arn
  tags                     = local.tags
}

################################################################################
# RDS cross-region replica — primary → dr
################################################################################

module "rds_dr" {
  source = "../../modules/rds-cross-region"

  providers = {
    aws.primary = aws
    aws.dr      = aws.dr
  }

  db_identifier          = "myapp-postgres"
  primary_db_arn         = var.primary_rds_arn
  replica_instance_class = "db.r6g.large"
  dr_subnet_group_name   = var.dr_db_subnet_group
  dr_security_group_ids  = [var.dr_db_security_group_id]
  monitoring_role_arn    = var.rds_monitoring_role_arn
  max_replica_lag_seconds = 60
  dr_sns_topic_arn       = var.dr_sns_topic_arn
  environment            = local.env
  tags                   = local.tags
}

################################################################################
# S3 cross-region replication — application data + assets
################################################################################

module "app_data_replication" {
  source = "../../modules/s3-replication"

  providers = {
    aws.primary = aws
    aws.dr      = aws.dr
  }

  source_bucket_name      = "myapp-data-${data.aws_caller_identity.current.account_id}"
  destination_bucket_name = "myapp-data-dr-${data.aws_caller_identity.current.account_id}"
  source_kms_key_arn      = var.primary_s3_kms_arn
  tags                    = local.tags
}

module "assets_replication" {
  source = "../../modules/s3-replication"

  providers = {
    aws.primary = aws
    aws.dr      = aws.dr
  }

  source_bucket_name      = "myapp-assets-${data.aws_caller_identity.current.account_id}"
  destination_bucket_name = "myapp-assets-dr-${data.aws_caller_identity.current.account_id}"
  source_kms_key_arn      = var.primary_s3_kms_arn
  tags                    = local.tags
}

variable "hosted_zone_id"              { type = string }
variable "private_hosted_zone_id"      { type = string }
variable "primary_alb_dns"             { type = string }
variable "primary_alb_zone_id"         { type = string }
variable "dr_alb_dns"                  { type = string }
variable "dr_alb_zone_id"              { type = string }
variable "primary_rds_arn"             { type = string }
variable "dr_db_subnet_group"          { type = string }
variable "dr_db_security_group_id"     { type = string }
variable "rds_monitoring_role_arn"     { type = string }
variable "dr_sns_topic_arn"            { type = string }
variable "primary_s3_kms_arn"          { type = string }
