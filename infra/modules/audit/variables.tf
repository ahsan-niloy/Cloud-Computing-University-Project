variable "name_prefix" {
  description = "Prefix applied to Name tags and resource identifiers"
  type        = string
  default     = "aura"
}

variable "vpc_id" {
  description = "ID of the VPC where the audit Lambda security group is created"
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs for the audit Lambda function"
  type        = list(string)
}

variable "db_sg_id" {
  description = "Security group ID of the RDS database to attach the MySQL 3306 ingress rule"
  type        = string
}

variable "db_endpoint" {
  description = "Hostname of the RDS database passed to the Lambda environment"
  type        = string
}

variable "db_name" {
  description = "Database name to query for flagged transfers"
  type        = string
  default     = "ledger"
}

variable "db_secret_name" {
  description = "Secrets Manager name of the read-only audit database credentials"
  type        = string
  default     = "aura/prod/audit-reader"
}

variable "report_bucket" {
  description = "Name of the S3 compliance bucket where CSV audit reports are uploaded"
  type        = string
  default     = "aura-compliance-ak-seng4620-x7k2"
}

variable "threshold_cad" {
  description = "CAD transfer amount threshold above which transfers are flagged"
  type        = string
  default     = "10000.00"
}

variable "schedule_expression" {
  description = "EventBridge Scheduler expression for running the audit report"
  type        = string
  default     = "cron(30 3 * * ? *)"
}

variable "schedule_timezone" {
  description = "IANA timezone for the EventBridge Scheduler cron expression"
  type        = string
  default     = "America/Toronto"
}

variable "ses_sender" {
  description = "Verified SES email address used as the sender for audit report emails"
  type        = string
}

variable "compliance_email" {
  description = "Email address receiving SNS alerts and SES audit report attachments"
  type        = string
}

variable "admin_principal_arns" {
  description = "Admin IAM user ARNs allowed to read the audit reader secret alongside the Lambda role"
  type        = list(string)
  default = [
    "arn:aws:iam::832866945974:user/Ahsan-Admin",
    "arn:aws:iam::832866945974:user/Kareena-Admin",
  ]
}
