# ------------------------------------------------------------------------------
# Data Sources & Packaging
# ------------------------------------------------------------------------------

# Look up the existing audit-reader secret created out-of-band
data "aws_secretsmanager_secret" "audit_reader" {
  name = var.db_secret_name
}

# Zip the pre-built Lambda package produced by the CI/CD build step
data "archive_file" "audit_report" {
  type        = "zip"
  source_dir  = "${path.module}/../../../build/audit_report"
  output_path = "${path.module}/../../../build/audit_report.zip"
}

# ------------------------------------------------------------------------------
# Security Group & Rules
# ------------------------------------------------------------------------------

# Security group for the audit Lambda: outbound HTTPS (AWS APIs via NAT) and MySQL 3306 to RDS only
resource "aws_security_group" "lambda" {
  name        = "${var.name_prefix}-audit-lambda-sg"
  description = "Security group for the Aura AML audit Lambda; allows HTTPS 443 outbound and MySQL 3306 to RDS"
  vpc_id      = var.vpc_id

  tags = {
    Name = "${var.name_prefix}-audit-lambda-sg"
  }
}

resource "aws_vpc_security_group_egress_rule" "lambda_https_out" {
  security_group_id = aws_security_group.lambda.id
  description       = "Allow HTTPS 443 outbound for Secrets Manager, S3, SNS, and SES via NAT"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "lambda_to_db" {
  security_group_id            = aws_security_group.lambda.id
  description                  = "Allow MySQL 3306 outbound to the RDS database security group"
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = var.db_sg_id
}

# Allow the audit Lambda to reach MySQL 3306 on the existing RDS security group
resource "aws_vpc_security_group_ingress_rule" "db_from_lambda" {
  security_group_id            = var.db_sg_id
  description                  = "Allow MySQL 3306 inbound from the Aura audit Lambda security group"
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.lambda.id
}

# ------------------------------------------------------------------------------
# Notifications (SNS & SES)
# ------------------------------------------------------------------------------

# SNS topic for AML audit summaries and Lambda error alarms
resource "aws_sns_topic" "alerts" {
  name = "${var.name_prefix}-compliance-alerts"

  tags = {
    Name = "${var.name_prefix}-compliance-alerts"
  }
}

# Email subscription delivering compliance alerts to the compliance mailbox
resource "aws_sns_topic_subscription" "compliance_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.compliance_email
}

# SES email identities for the sender and recipient (deduplicated if both use the same address)
resource "aws_sesv2_email_identity" "audit" {
  for_each       = toset([var.ses_sender, var.compliance_email])
  email_identity = each.value
}

# ------------------------------------------------------------------------------
# CloudWatch Log Group
# ------------------------------------------------------------------------------

# Explicit log group with retention so audit run logs are kept without growing unbounded
resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${var.name_prefix}-audit-report"
  retention_in_days = 90

  tags = {
    Name = "${var.name_prefix}-audit-report-logs"
  }
}

# ------------------------------------------------------------------------------
# IAM Role & Inline Policy for Lambda
# ------------------------------------------------------------------------------

# Execution role for the audit Lambda; uses an inline policy rather than managed policies
resource "aws_iam_role" "lambda" {
  name        = "${var.name_prefix}-audit-lambda-role"
  description = "Least-privilege execution role for the Aura AML audit report Lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.name_prefix}-audit-lambda-role"
  }
}

# Least-privilege inline policy scoped to VPC ENIs, this log group, the audit secret, S3 prefix, SNS topic, and SES
resource "aws_iam_role_policy" "lambda" {
  name = "${var.name_prefix}-audit-lambda-policy"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # EC2 does not support resource-level scoping for these ENI actions, so Resource must be "*"
        Sid    = "VpcEniManagement"
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DescribeSubnets",
          "ec2:DeleteNetworkInterface",
          "ec2:AssignPrivateIpAddresses",
          "ec2:UnassignPrivateIpAddresses"
        ]
        Resource = "*"
      },
      {
        Sid    = "WriteAuditLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.lambda.arn}:*"
      },
      {
        Sid      = "ReadAuditDbSecret"
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = data.aws_secretsmanager_secret.audit_reader.arn
      },
      {
        Sid      = "UploadAuditReportsOnly"
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "arn:aws:s3:::${var.report_bucket}/audit-reports/*"
      },
      {
        Sid      = "PublishComplianceAlerts"
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.alerts.arn
      },
      {
        Sid    = "SendAuditEmail"
        Effect = "Allow"
        Action = [
          "ses:SendEmail",
          "ses:SendRawEmail"
        ]
        Resource = [for identity in aws_sesv2_email_identity.audit : identity.arn]
      }
    ]
  })
}

# Resource policy locking down the audit-reader secret so only the Lambda role and admins can read it
resource "aws_secretsmanager_secret_policy" "audit_reader" {
  secret_arn = data.aws_secretsmanager_secret.audit_reader.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyAllExceptAuditLambdaAndAdmins"
        Effect    = "Deny"
        Principal = "*"
        Action    = "secretsmanager:GetSecretValue"
        Resource  = "*"
        Condition = {
          ArnNotEquals = {
            "aws:PrincipalArn" = concat([aws_iam_role.lambda.arn], var.admin_principal_arns)
          }
        }
      }
    ]
  })
}

# ------------------------------------------------------------------------------
# Lambda Function
# ------------------------------------------------------------------------------

# Scheduled AML audit Lambda running in the private subnets on Python 3.13 (Graviton arm64)
resource "aws_lambda_function" "audit_report" {
  function_name    = "${var.name_prefix}-audit-report"
  description      = "Queries RDS for transfers over the CAD threshold, archives a CSV to S3, and notifies compliance"
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.audit_report.output_path
  source_code_hash = data.archive_file.audit_report.output_base64sha256
  timeout          = 30
  memory_size      = 256

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda.id]
  }

  environment {
    variables = {
      DB_HOST       = var.db_endpoint
      DB_SECRET_ARN = data.aws_secretsmanager_secret.audit_reader.arn
      DB_NAME       = var.db_name
      REPORT_BUCKET = var.report_bucket
      SNS_TOPIC_ARN = aws_sns_topic.alerts.arn
      SES_SENDER    = var.ses_sender
      SES_RECIPIENT = var.compliance_email
      THRESHOLD_CAD = var.threshold_cad
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy.lambda,
  ]

  tags = {
    Name = "${var.name_prefix}-audit-report"
  }
}

# ------------------------------------------------------------------------------
# EventBridge Scheduler
# ------------------------------------------------------------------------------

# Role assumed by EventBridge Scheduler to invoke only the audit Lambda
resource "aws_iam_role" "scheduler" {
  name        = "${var.name_prefix}-audit-scheduler-role"
  description = "Allows EventBridge Scheduler to invoke the Aura AML audit Lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "scheduler.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.name_prefix}-audit-scheduler-role"
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name = "${var.name_prefix}-audit-scheduler-invoke"
  role = aws_iam_role.scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "InvokeAuditLambdaOnly"
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = aws_lambda_function.audit_report.arn
      }
    ]
  })
}

# Daily schedule invoking the audit Lambda in America/Toronto time
resource "aws_scheduler_schedule" "daily_audit" {
  name                         = "${var.name_prefix}-audit-daily"
  description                  = "Triggers the Aura AML audit report Lambda daily"
  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.audit_report.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ lookback_hours = 24 })

    # Retry a failed invocation (e.g. a brief RDS or NAT outage) for up to one hour
    retry_policy {
      maximum_retry_attempts       = 2
      maximum_event_age_in_seconds = 3600
    }
  }
}

# ------------------------------------------------------------------------------
# CloudWatch Error Alarm
# ------------------------------------------------------------------------------

# Fires to the compliance SNS topic if the audit Lambda throws any unhandled error
resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  alarm_name          = "${var.name_prefix}-audit-errors"
  alarm_description   = "Alerts compliance if the Aura AML audit report Lambda encounters an error"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    FunctionName = aws_lambda_function.audit_report.function_name
  }

  alarm_actions = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${var.name_prefix}-audit-errors"
  }
}
