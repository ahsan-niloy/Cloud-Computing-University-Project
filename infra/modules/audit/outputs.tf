output "lambda_function_name" {
  description = "Name of the AML audit report Lambda function"
  value       = aws_lambda_function.audit_report.function_name
}

output "lambda_function_arn" {
  description = "ARN of the AML audit report Lambda function"
  value       = aws_lambda_function.audit_report.arn
}

output "sns_topic_arn" {
  description = "ARN of the compliance alerts SNS topic"
  value       = aws_sns_topic.alerts.arn
}

output "schedule_arn" {
  description = "ARN of the EventBridge Scheduler daily audit schedule"
  value       = aws_scheduler_schedule.daily_audit.arn
}
