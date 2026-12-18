terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
  }
}

locals {
  # Only the webhook URL is secret; whether Slack alerting is configured is safe metadata for counts and outputs.
  slack_webhook_enabled = nonsensitive(trimspace(var.slack_webhook_url) != "")
  lambda_artifact_dir   = "${path.module}/../../../lambdas/dist"
  daily_budget_enabled  = var.daily_budget_usd > 0
}

resource "aws_sns_topic" "alerts" {
  region            = var.region
  name              = "${var.stack_name}-alerts"
  display_name      = "RunsOn Alerts"
  kms_master_key_id = var.kms_key_arn != "" ? var.kms_key_arn : null

  tags = merge(
    var.tags,
    {
      Name = "${var.stack_name}-alerts"
    }
  )
}

resource "aws_sns_topic_policy" "alerts" {
  count = local.daily_budget_enabled ? 1 : 0

  region = var.region

  arn = aws_sns_topic.alerts.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowBudgetsPublish"
        Effect = "Allow"
        Principal = {
          Service = "budgets.amazonaws.com"
        }
        Action   = "SNS:Publish"
        Resource = aws_sns_topic.alerts.arn
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = var.account_id
          }
        }
      }
    ]
  })
}

resource "aws_budgets_budget" "app_daily_budget" {
  count = local.daily_budget_enabled ? 1 : 0

  account_id        = var.account_id
  name              = "${var.stack_name}-app-daily-budget"
  budget_type       = "COST"
  limit_amount      = tostring(var.daily_budget_usd)
  limit_unit        = "USD"
  time_unit         = "DAILY"
  time_period_start = "2024-01-01_00:00"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:%s$%s", var.cost_allocation_tag, var.stack_name)]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    notification_type         = "ACTUAL"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  tags = merge(
    var.tags,
    {
      Name = "${var.stack_name}-app-daily-budget"
    }
  )
}

resource "aws_sns_topic_subscription" "email" {
  region    = var.region
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.email
}

resource "aws_iam_role" "slack_webhook" {
  count = local.slack_webhook_enabled ? 1 : 0

  name = "${var.stack_name}-slack-webhook-role"

  permissions_boundary = var.permission_boundary_arn != "" ? var.permission_boundary_arn : null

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

  tags = merge(
    var.tags,
    {
      Name = "${var.stack_name}-slack-webhook-role"
    }
  )
}

resource "aws_cloudwatch_log_group" "slack_webhook" {
  count = local.slack_webhook_enabled ? 1 : 0

  region = var.region

  name              = "/runs-on/${var.stack_name}/lambda/slack-webhook"
  retention_in_days = var.log_retention_days

  tags = merge(
    var.tags,
    {
      Name = "${var.stack_name}-slack-webhook"
    }
  )
}

resource "aws_iam_role_policy" "slack_webhook_logs" {
  count = local.slack_webhook_enabled ? 1 : 0

  name = "RunsOnSlackWebhookLogPermissions"
  role = aws_iam_role.slack_webhook[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents",
        ]
        Resource = "${aws_cloudwatch_log_group.slack_webhook[0].arn}:*"
      },
    ]
  })
}

resource "aws_lambda_function" "slack_webhook" {
  count = local.slack_webhook_enabled ? 1 : 0

  region = var.region

  function_name = "${var.stack_name}-slack-webhook"
  role          = aws_iam_role.slack_webhook[0].arn
  runtime       = "python3.14"
  handler       = "index.handler"
  timeout       = 10
  memory_size   = 128

  filename         = "${local.lambda_artifact_dir}/slack-webhook.zip"
  source_code_hash = filebase64sha256("${local.lambda_artifact_dir}/slack-webhook.zip")

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.slack_webhook[0].name
  }

  environment {
    variables = {
      SLACK_WEBHOOK_URL = var.slack_webhook_url
      STACK_NAME        = var.stack_name
    }
  }

  tags = merge(
    var.tags,
    {
      Name = "${var.stack_name}-slack-webhook"
    }
  )

  depends_on = [
    aws_iam_role_policy.slack_webhook_logs,
  ]
}

resource "aws_lambda_permission" "slack_webhook" {
  count = local.slack_webhook_enabled ? 1 : 0

  region = var.region

  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.slack_webhook[0].function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.alerts.arn
}

resource "aws_sns_topic_subscription" "slack_webhook" {
  count = local.slack_webhook_enabled ? 1 : 0

  region = var.region

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.slack_webhook[0].arn

  depends_on = [aws_lambda_permission.slack_webhook]
}
