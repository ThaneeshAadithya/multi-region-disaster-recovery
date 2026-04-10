variable "service_name"           { type = string }
variable "dns_name"               { type = string; description = "e.g. api.example.com" }
variable "hosted_zone_id"         { type = string }
variable "private_hosted_zone_id" { type = string; default = "" }
variable "health_check_path"      { type = string; default = "/health" }
variable "primary_alb_dns"        { type = string }
variable "primary_alb_zone_id"    { type = string }
variable "secondary_alb_dns"      { type = string }
variable "secondary_alb_zone_id"  { type = string }
variable "sns_topic_arn"          { type = string; description = "SNS topic for health check failure alerts" }
variable "tags"                   { type = map(string); default = {} }
