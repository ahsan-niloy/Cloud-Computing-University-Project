output "alb_dns_name" {
  description = "Public DNS name of the production Application Load Balancer"
  value       = module.app.alb_dns_name
}

output "audit_lambda_function_name" {
  description = "Name of the AML audit report Lambda function"
  value       = module.audit.lambda_function_name
}

output "audit_sns_topic_arn" {
  description = "ARN of the compliance alerts SNS topic"
  value       = module.audit.sns_topic_arn
}
