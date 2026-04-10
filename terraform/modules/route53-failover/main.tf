################################################################################
# Route53 Failover Module
# Creates health checks and failover DNS records for active-passive DR
# Primary record: us-east-1 ALB
# Secondary record: us-west-2 ALB (activated when primary health check fails)
################################################################################

data "aws_region" "current" {}

################################################################################
# Health check — monitors primary ALB endpoint
################################################################################

resource "aws_route53_health_check" "primary" {
  fqdn              = var.primary_alb_dns
  port              = 443
  type              = "HTTPS"
  resource_path     = var.health_check_path
  failure_threshold = 2          # Fail after 2 consecutive failures
  request_interval  = 10         # Check every 10 seconds
  measure_latency   = true

  # Check from multiple Route53 health checker regions
  regions = ["us-east-1", "eu-west-1", "ap-southeast-1"]

  # Alert when health check fails
  cloudwatch_alarm_name   = aws_cloudwatch_metric_alarm.primary_health.alarm_name
  cloudwatch_alarm_region = "us-east-1"
  insufficient_data_health_status = "Failure"

  tags = merge(var.tags, {
    Name = "${var.service_name}-primary-health-check"
    Role = "primary"
  })
}

resource "aws_route53_health_check" "secondary" {
  fqdn              = var.secondary_alb_dns
  port              = 443
  type              = "HTTPS"
  resource_path     = var.health_check_path
  failure_threshold = 2
  request_interval  = 10
  measure_latency   = true
  regions           = ["us-east-1", "eu-west-1", "ap-southeast-1"]

  tags = merge(var.tags, {
    Name = "${var.service_name}-secondary-health-check"
    Role = "secondary"
  })
}

################################################################################
# CloudWatch alarm — triggers PagerDuty when primary health check fails
################################################################################

resource "aws_cloudwatch_metric_alarm" "primary_health" {
  alarm_name          = "${var.service_name}-primary-health-check-failed"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 1
  metric_name         = "HealthCheckStatus"
  namespace           = "AWS/Route53"
  period              = 60
  statistic           = "Minimum"
  threshold           = 1
  alarm_description   = "PRIMARY region health check FAILED — DR failover may have triggered"

  dimensions = {
    HealthCheckId = aws_route53_health_check.primary.id
  }

  alarm_actions = [var.sns_topic_arn]
  ok_actions    = [var.sns_topic_arn]

  tags = var.tags
}

################################################################################
# DNS failover records
################################################################################

# Primary record — routes to us-east-1 when healthy
resource "aws_route53_record" "primary" {
  zone_id = var.hosted_zone_id
  name    = var.dns_name
  type    = "A"

  failover_routing_policy {
    type = "PRIMARY"
  }

  set_identifier  = "${var.service_name}-primary"
  health_check_id = aws_route53_health_check.primary.id

  alias {
    name                   = var.primary_alb_dns
    zone_id                = var.primary_alb_zone_id
    evaluate_target_health = true
  }
}

# Secondary (failover) record — activated when primary health check fails
resource "aws_route53_record" "secondary" {
  zone_id = var.hosted_zone_id
  name    = var.dns_name
  type    = "A"

  failover_routing_policy {
    type = "SECONDARY"
  }

  set_identifier  = "${var.service_name}-secondary"
  health_check_id = aws_route53_health_check.secondary.id

  alias {
    name                   = var.secondary_alb_dns
    zone_id                = var.secondary_alb_zone_id
    evaluate_target_health = true
  }
}

# Latency-based records for internal services (no failover — latency only)
resource "aws_route53_record" "internal_primary" {
  zone_id = var.private_hosted_zone_id
  name    = "internal-${var.dns_name}"
  type    = "A"

  latency_routing_policy {
    region = "us-east-1"
  }

  set_identifier = "${var.service_name}-internal-primary"

  alias {
    name                   = var.primary_alb_dns
    zone_id                = var.primary_alb_zone_id
    evaluate_target_health = true
  }
}

resource "aws_route53_record" "internal_secondary" {
  zone_id = var.private_hosted_zone_id
  name    = "internal-${var.dns_name}"
  type    = "A"

  latency_routing_policy {
    region = "us-west-2"
  }

  set_identifier = "${var.service_name}-internal-secondary"

  alias {
    name                   = var.secondary_alb_dns
    zone_id                = var.secondary_alb_zone_id
    evaluate_target_health = true
  }
}
