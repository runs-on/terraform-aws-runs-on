# Alarms (cloudwatch_alarms) and the dashboard (cloudwatch_dashboard), as the
# stack's. The PromQL alarms read what runs-ond exports
# (docs/v4/ARCHITECTURE.md, "Metrics"); the others read AWS metrics, so they
# still fire when runs-ond is down.

locals {
  # Reports need the cost allocation tag, which they filter by.
  cost_reports = var.runners.cost_allocation_tag == "" ? "no" : var.monitoring.cost_reports
  # BYOC hosts bring the alarms whatever monitoring.cloudwatch_alarms says: a host that
  # stops reporting must be heard of, and an Auto Scaling group of hosts
  # follows a metric the controller writes to CloudWatch.
  has_alarms = var.monitoring.cloudwatch_alarms || var.byoc
  # runs-ond exports its metrics to CloudWatch for either.
  cloudwatch_metrics = local.has_alarms || var.monitoring.cloudwatch_dashboard
}

resource "aws_sns_topic" "alarms" {
  name = "${local.name}-alarms"
  tags = local.tags
}

# AWS Budgets publishes to the topic (monitoring.budget_daily_usd).
resource "aws_sns_topic_policy" "alarms" {
  count = local.budget ? 1 : 0
  arn   = aws_sns_topic.alarms.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow", Principal = { Service = "budgets.amazonaws.com" }, Action = "sns:Publish", Resource = aws_sns_topic.alarms.arn
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
}

resource "aws_budgets_budget" "daily" {
  count        = local.budget ? 1 : 0
  name         = "${local.name}-${local.region}-daily"
  budget_type  = "COST"
  time_unit    = "DAILY"
  limit_amount = tostring(var.monitoring.budget_daily_usd)
  limit_unit   = "USD"
  cost_filter {
    name   = "Region"
    values = [local.region]
  }
  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:%s$%s", var.runners.cost_allocation_tag, local.name)]
  }
  notification {
    notification_type         = "ACTUAL"
    comparison_operator       = "GREATER_THAN"
    threshold_type            = "PERCENTAGE"
    threshold                 = 100
    subscriber_sns_topic_arns = [aws_sns_topic.alarms.arn]
  }
  depends_on = [aws_sns_topic_policy.alarms]
}

# Alerts to Slack (alert_slack_webhook_url), by v3's function.
resource "aws_iam_role" "slack_alerts" {
  count                = local.slack ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 15)}-slack-alerts-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "slack_alerts" {
  count      = local.slack ? 1 : 0
  role       = aws_iam_role.slack_alerts[0].name
  policy_arn = local.lambda_basic
}

resource "aws_cloudwatch_log_group" "slack_alerts" {
  count             = local.slack ? 1 : 0
  name              = "/runs-on/${local.name}/slack-alerts"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "slack_alerts" {
  count            = local.slack ? 1 : 0
  function_name    = "${local.name}-slack-alerts"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 10
  role             = aws_iam_role.slack_alerts[0].arn
  filename         = "${path.module}/lambdas/dist/slack-alerts.zip"
  source_code_hash = filebase64sha256("${path.module}/lambdas/dist/slack-alerts.zip")
  environment {
    variables = { SLACK_WEBHOOK_URL = var.alert_slack_webhook_url, STACK_NAME = local.name }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.slack_alerts[0].name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.slack_alerts]
}

resource "aws_lambda_permission" "slack_alerts" {
  count         = local.slack ? 1 : 0
  function_name = aws_lambda_function.slack_alerts[0].function_name
  action        = "lambda:InvokeFunction"
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.alarms.arn
}

resource "aws_sns_topic_subscription" "slack_alerts" {
  count      = local.slack ? 1 : 0
  topic_arn  = aws_sns_topic.alarms.arn
  protocol   = "lambda"
  endpoint   = aws_lambda_function.slack_alerts[0].arn
  depends_on = [aws_lambda_permission.slack_alerts]
}

resource "aws_sns_topic_subscription" "alarm_email" {
  count     = var.monitoring.alarm_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.monitoring.alarm_email
}

locals {
  budget        = var.monitoring.budget_daily_usd > 0 && var.runners.cost_allocation_tag != ""
  slack         = nonsensitive(var.alert_slack_webhook_url != "")
  alarm_actions = concat([aws_sns_topic.alarms.arn], var.monitoring.alarm_actions)
  # The stack's series: runs-ond tags its metrics with its stack.
  S = "\"@resource.runs_on.stack\"=\"${local.name}\""

  # AWS metrics: the sum or max of FILL(METRICS(), 0) over the series.
  aws_alarms = {
    dead-letters = {
      description = "The dead-letter queue holds messages: events, webhooks or sandbox requests runs-ond failed to process 5 times."
      expression  = "SUM(FILL(METRICS(), 0))", threshold = 0, periods = 1
      series      = { dlq = { namespace = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", stat = "Maximum", period = 300, dimensions = { QueueName = aws_sqs_queue.dead_letters.name } } }
    }
  }
  promql_alarms = {
    controller-down = {
      description = "No runs-ond holds the lease, metrics stopped, or a kernel loop is wedged (plan or timer over 60 s, sweep over 180 s)."
      query       = "max(max_over_time({\"runs_on.lease.held\", ${local.S}}[2m])) < 1 or absent_over_time({\"runs_on.lease.held\", ${local.S}}[3m]) or max by (\"loop\") ({\"runs_on.kernel.loop.lag\", ${local.S}, \"loop\"=\"sweep\"}) > 180 or max by (\"loop\") ({\"runs_on.kernel.loop.lag\", ${local.S}, \"loop\"=~\"plan|timer\"}) > 60"
      pending     = 120, recovery = 120
    }
    jobs-waiting = {
      description = "A job has waited more than 15 minutes, the job queue time p95 is above monitoring.job_queue_alarm_seconds, a queued job was dropped after 24 h (a lost webhook, or a job that never got capacity), jobs of a BYOC runner have waited over 5 minutes for a slot (add hosts to its group: roc stack byoc ls shows the slots), or a MicroVM image failed to build (roc stack images info NAME says why)."
      query       = "max by (\"runs_on.adapter\") ({\"runs_on.jobs.queued.oldest_age\", ${local.S}}) > 900 or histogram_quantile(0.95, sum by (\"runs_on.adapter\") (sum_over_time({\"runs_on.job.queue.duration\", ${local.S}}[15m]))) > ${var.monitoring.job_queue_alarm_seconds} or sum(sum_over_time({\"runs_on.jobs.expired\", ${local.S}}[15m])) > 0 or sum(sum_over_time({\"runs_on.sandbox.launches\", ${local.S}, \"runs_on.launch.result\"=\"busy\"}[2m])) > 0 or max({\"runs_on.microvm.images.failed\", ${local.S}}) > 0"
      pending     = 300, recovery = 300
    }
    launch-failing = {
      description = "Machines fail: launches refused for configuration or quota (never heals by itself), over half of them failing for capacity or throttling, over 5% of sandboxes ending without booting or failing setup (a bad image or agent), or a sandbox draining for over 10 minutes (terminations fail and instances keep running)."
      query       = "sum by (\"runs_on.launch.result\") (sum_over_time({\"runs_on.sandbox.launches\", ${local.S}, \"runs_on.launch.result\"=~\"invalid|quota\"}[5m])) > 0 or (sum(sum_over_time({\"runs_on.sandbox.launches\", ${local.S}, \"runs_on.launch.result\"=~\"capacity|throttled\"}[10m])) / sum(sum_over_time({\"runs_on.sandbox.launches\", ${local.S}}[10m])) > 0.5 and sum(sum_over_time({\"runs_on.sandbox.launches\", ${local.S}}[10m])) >= 5) or (sum(sum_over_time({\"runs_on.sandbox.ended\", ${local.S}, \"runs_on.sandbox.end.reason\"=~\"boot_timeout|setup_failed\"}[15m])) / sum(sum_over_time({\"runs_on.sandbox.ended\", ${local.S}}[15m])) > 0.05 and sum(sum_over_time({\"runs_on.sandbox.ended\", ${local.S}, \"runs_on.sandbox.end.reason\"=~\"boot_timeout|setup_failed\"}[15m])) >= 2) or max by (\"runs_on.adapter\") ({\"runs_on.sandbox.state.oldest_age\", ${local.S}, \"runs_on.sandbox.state\"=\"draining\"}) > 600"
      pending     = 300, recovery = 900
    }
    github-pushback = {
      description = "GitHub answers 403 or 429, or the App has under 500 API calls left."
      query       = "sum by (\"http.response.status_code\") (sum_over_time({\"runs_on.github.requests\", ${local.S}, \"http.response.status_code\"=~\"403|429\"}[5m])) > 0 or min({\"runs_on.github.rate_limit.remaining\", ${local.S}}) < 500"
      pending     = 300, recovery = 600
    }
    aws-throttled = {
      description = "Over 1% of AWS API attempts are throttled, or DynamoDB throttled the controller in the last 15 minutes."
      query       = "sum(sum_over_time({\"runs_on.aws.requests\", ${local.S}, \"error.type\"=\"throttled\"}[10m])) / sum(sum_over_time({\"runs_on.aws.requests\", ${local.S}}[10m])) > 0.01 or sum(sum_over_time({\"runs_on.aws.requests\", ${local.S}, \"rpc.service\"=\"DynamoDB\", \"error.type\"=\"throttled\"}[15m])) > 0"
      pending     = 600, recovery = 600
    }
    invariants = {
      description = "A second writer (fence conflict), or a security signal: a workload sent an agent event for another instance (the runs-ond log names it, 'agent events refused')."
      query       = "sum(sum_over_time({\"runs_on.store.conflicts\", ${local.S}}[5m])) > 0 or sum(sum_over_time({\"runs_on.events\", ${local.S}, \"outcome\"=\"refused_sender_mismatch\"}[5m])) > 0"
      pending     = 0, recovery = 900
    }
    license-invalid = {
      description = "The license is invalid or missing (the status page and runs-ond's log say why): get one at https://runs-on.com/pricing and set the stack's license key."
      query       = "max({\"runs_on.license.valid\", ${local.S}}) < 1"
      pending     = 300, recovery = 300
    }
    spot-quota = {
      description = "EC2 refused spot launches for the account's spot vCPU quota, so those jobs run on-demand, which costs more. runs-ond's log names the families ('spot quota exhausted'); raise the quota in Service Quotas."
      query       = "sum(sum_over_time({\"runs_on.spot.quota_exceeded\", ${local.S}}[15m])) > 0"
      pending     = 0, recovery = 900
    }
  }
  webhooks_refused = {
    description = "GitHub's webhook deliveries are lost: the webhook function failed, was throttled or was blocked (GitHub does not retry), or deliveries GitHub lists as its own were refused for a bad signature (the stack's webhook secret no longer matches the GitHub App's). Jobs are only found by polling, late."
    query       = "max({\"runs_on.webhook.deliveries.refused\", ${local.S}}) > 0 or max({\"runs_on.webhook.deliveries.failed\", ${local.S}}) > 0"
    pending     = 0, recovery = 600
  }
}

resource "aws_cloudwatch_metric_alarm" "aws" {
  for_each            = local.has_alarms ? local.aws_alarms : {}
  alarm_name          = "${local.name}-${each.key}"
  alarm_description   = each.value.description
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value.threshold
  evaluation_periods  = each.value.periods
  treat_missing_data  = "notBreaching"
  metric_query {
    id          = "total"
    expression  = each.value.expression
    return_data = true
  }
  dynamic "metric_query" {
    for_each = each.value.series
    content {
      id = metric_query.key
      metric {
        namespace   = metric_query.value.namespace
        metric_name = metric_query.value.metric
        stat        = metric_query.value.stat
        period      = metric_query.value.period
        dimensions  = metric_query.value.dimensions
      }
    }
  }
  tags = local.tags
}

resource "aws_cloudwatch_metric_alarm" "promql" {
  for_each            = local.has_alarms ? merge(local.promql_alarms, local.github_webhook ? { webhooks-refused = local.webhooks_refused } : {}) : {}
  alarm_name          = "${local.name}-${each.key}"
  alarm_description   = each.value.description
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
  evaluation_interval = 60
  evaluation_criteria {
    promql_criteria {
      query           = each.value.query
      pending_period  = each.value.pending
      recovery_period = each.value.recovery
    }
  }
  tags = local.tags
}

resource "aws_cloudwatch_dashboard" "this" {
  count = var.monitoring.cloudwatch_dashboard ? 1 : 0
  # Dashboard names are global to the account: the region keeps a stack of the
  # same name in another region from being refused.
  dashboard_name = "${local.name}-${local.region}"
  # The stack's dashboard (make cloudformation-sync keeps them the same).
  dashboard_body = jsonencode(jsondecode(templatefile("${path.module}/dashboard.json.tmpl", {
    Stack = local.name, Region = local.region, Partition = local.partition, AccountId = local.account,
    S     = replace(local.S, "\"", "\\\""),
    # A product's section (stack.yaml: the same, under HasGitHub, ...), and
    # the BYOC hosts' (HasBYOC).
    github = local.github, claude_code = local.claude_code, sandbox = local.sandbox, byoc = var.byoc,
  })))
}

# The dashboard's board (lambdas/board.py): its custom widgets of the work
# running now (CTL#running) and of the daily spend (Cost Explorer, kept in
# BOARD#spend). Dashboard viewers need lambda:InvokeFunction on it.
resource "aws_iam_role" "board" {
  count                = var.monitoring.cloudwatch_dashboard ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 22)}-board-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "board" {
  count      = var.monitoring.cloudwatch_dashboard ? 1 : 0
  role       = aws_iam_role.board[0].name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "board" {
  count = var.monitoring.cloudwatch_dashboard ? 1 : 0
  name  = "board"
  role  = aws_iam_role.board[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = "dynamodb:GetItem", Resource = aws_dynamodb_table.state.arn
        Condition = { "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["CTL#running", "BOARD#spend"] } }
      },
      {
        Effect    = "Allow", Action = "dynamodb:PutItem", Resource = aws_dynamodb_table.state.arn
        Condition = { "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["BOARD#spend"] } }
      },
      { Effect = "Allow", Action = "ce:GetCostAndUsage", Resource = "*" },
    ]
  })
}

resource "aws_cloudwatch_log_group" "board" {
  count             = var.monitoring.cloudwatch_dashboard ? 1 : 0
  name              = "/runs-on/${local.name}/board"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "board" {
  count            = var.monitoring.cloudwatch_dashboard ? 1 : 0
  function_name    = "${local.name}-board"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 15
  role             = aws_iam_role.board[0].arn
  filename         = local.lambda_zip["board"]
  source_code_hash = filebase64sha256(local.lambda_zip["board"])
  environment {
    variables = { TABLE = aws_dynamodb_table.state.name, STACK = local.name, COST_TAG = var.runners.cost_allocation_tag }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.board[0].name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.board]
}
