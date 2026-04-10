output "primary_health_check_id"   { value = aws_route53_health_check.primary.id }
output "secondary_health_check_id" { value = aws_route53_health_check.secondary.id }
output "primary_record_fqdn"       { value = aws_route53_record.primary.fqdn }
output "secondary_record_fqdn"     { value = aws_route53_record.secondary.fqdn }
output "health_alarm_name"         { value = aws_cloudwatch_metric_alarm.primary_health.alarm_name }
