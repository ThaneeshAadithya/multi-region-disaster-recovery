variable "db_identifier"            { type = string }
variable "primary_db_arn"           { type = string; description = "ARN of the primary RDS instance in us-east-1" }
variable "replica_instance_class"   { type = string; default = "db.r6g.large" }
variable "dr_subnet_group_name"     { type = string }
variable "dr_security_group_ids"    { type = list(string) }
variable "monitoring_role_arn"      { type = string }
variable "parameter_group_name"     { type = string; default = "default.postgres15" }
variable "max_replica_lag_seconds"  { type = number; default = 60; description = "Alert if lag exceeds this — affects RPO" }
variable "dr_sns_topic_arn"         { type = string }
variable "environment"              { type = string; default = "prod" }
variable "tags"                     { type = map(string); default = {} }
