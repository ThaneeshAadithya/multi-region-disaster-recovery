output "replica_id"         { value = aws_db_instance.replica.identifier }
output "replica_arn"        { value = aws_db_instance.replica.arn }
output "replica_endpoint"   { value = aws_db_instance.replica.address }
output "replica_port"       { value = aws_db_instance.replica.port }
output "dr_kms_key_arn"     { value = aws_kms_key.dr_replica.arn }
output "replica_lag_alarm"  { value = aws_cloudwatch_metric_alarm.replica_lag.alarm_name }
