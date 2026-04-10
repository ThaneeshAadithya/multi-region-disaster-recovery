################################################################################
# DR Region Infrastructure — us-west-2
# Standby EKS cluster (scaled to 0), DR-specific resources
################################################################################
terraform {
  required_version = ">= 1.7.0"
  required_providers {
    aws = { source = "hashicorp/aws"; version = ">= 5.0" }
  }
  backend "s3" {}
}

provider "aws" {
  region = "us-west-2"
  default_tags { tags = local.tags }
}

locals {
  env    = "prod-dr"
  region = "us-west-2"
  tags = {
    Environment = local.env
    ManagedBy   = "terraform"
    Owner       = "platform-team"
    DR          = "secondary"
  }
}

################################################################################
# SNS — DR-region alerts
################################################################################

resource "aws_sns_topic" "dr_alerts" {
  name              = "dr-alerts-secondary"
  kms_master_key_id = "alias/aws/sns"
  tags              = local.tags
}

################################################################################
# VPC for DR EKS cluster (mirrors primary VPC)
################################################################################

module "dr_vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"

  name = "eks-dr-vpc"
  cidr = "10.1.0.0/16"   # Non-overlapping with primary (10.0.0.0/16)

  azs             = ["us-west-2a", "us-west-2b", "us-west-2c"]
  private_subnets = ["10.1.1.0/24", "10.1.2.0/24", "10.1.3.0/24"]
  public_subnets  = ["10.1.101.0/24", "10.1.102.0/24", "10.1.103.0/24"]

  enable_nat_gateway   = true
  single_nat_gateway   = true   # Cost saving in DR — upgrade to HA during failover
  enable_dns_hostnames = true
  enable_dns_support   = true

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    "karpenter.sh/discovery"          = "eks-dr"
  }
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  tags = local.tags
}

################################################################################
# EKS standby cluster — pre-warmed, workloads scaled to 0
################################################################################

module "eks_dr" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.0"

  cluster_name    = "eks-dr"
  cluster_version = var.eks_version

  vpc_id     = module.dr_vpc.vpc_id
  subnet_ids = module.dr_vpc.private_subnets

  cluster_endpoint_public_access = true

  # Minimal managed node group — keeps cluster alive for fast scale-up
  eks_managed_node_groups = {
    system = {
      instance_types = ["t3.medium"]
      min_size       = 1
      max_size       = 3
      desired_size   = 1   # Minimal — scale up during failover

      labels = { role = "system" }
      taints = [{
        key    = "CriticalAddonsOnly"
        value  = "true"
        effect = "NO_SCHEDULE"
      }]
    }
  }

  # Core addons
  cluster_addons = {
    coredns                = { most_recent = true }
    kube-proxy             = { most_recent = true }
    vpc-cni                = { most_recent = true }
    aws-ebs-csi-driver     = { most_recent = true }
  }

  tags = local.tags
}

variable "eks_version" { type = string; default = "1.29" }

output "cluster_name"     { value = module.eks_dr.cluster_name }
output "cluster_endpoint" { value = module.eks_dr.cluster_endpoint }
output "dr_vpc_id"        { value = module.dr_vpc.vpc_id }
output "dr_sns_topic_arn" { value = aws_sns_topic.dr_alerts.arn }
