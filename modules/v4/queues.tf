# Instances send through their role's identity policy, and the kernel
# authenticates each event by its SenderId (<RoleId>:<instance>). Only the
# kernel may consume/purge live queues, and sandbox roles may never administer
# or read DLQs, whatever the config's policies grant. Keep <= 7 actions per
# statement (AWS SQS policy quota) and never deny admin actions to deployment
# roles (so Terraform/CloudFormation can update and destroy queues).
locals {
  kernel_only_sqs_consume = [
    "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:PurgeQueue",
  ]
  sandbox_denied_sqs_admin = [
    "sqs:DeleteQueue", "sqs:SetQueueAttributes", "sqs:AddPermission", "sqs:RemovePermission",
  ]
  sandbox_denied_dlq_actions = [
    "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility",
    "sqs:PurgeQueue", "sqs:DeleteQueue", "sqs:SetQueueAttributes",
  ]
}

resource "aws_sqs_queue" "agent_events_dlq" {
  name                      = "${local.name}-agent-events-dlq"
  message_retention_seconds = 1209600
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "agent_events_dlq" {
  queue_url = aws_sqs_queue.agent_events_dlq.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.agent_events_dlq.arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.agent_events_dlq.arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_sqs_queue" "agent_events" {
  name                      = "${local.name}-agent-events"
  message_retention_seconds = 345600
  max_message_size          = 8192 # sandbox.MaxEventBytes
  redrive_policy            = jsonencode({ deadLetterTargetArn = aws_sqs_queue.agent_events_dlq.arn, maxReceiveCount = 5 })
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "agent_events" {
  queue_url = aws_sqs_queue.agent_events.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.agent_events.arn
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.sandbox_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.kernel_only_sqs_consume
        Resource  = aws_sqs_queue.agent_events.arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.agent_events.arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.agent_events.arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_sqs_queue" "ec2_events_dlq" {
  name                      = "${local.name}-ec2-events-dlq"
  message_retention_seconds = 1209600
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "ec2_events_dlq" {
  queue_url = aws_sqs_queue.ec2_events_dlq.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.ec2_events_dlq.arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.ec2_events_dlq.arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_sqs_queue" "ec2_events" {
  name           = "${local.name}-ec2-events"
  redrive_policy = jsonencode({ deadLetterTargetArn = aws_sqs_queue.ec2_events_dlq.arn, maxReceiveCount = 5 })
  tags           = local.tags
}

resource "aws_sqs_queue_policy" "ec2_events" {
  queue_url = aws_sqs_queue.ec2_events.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.ec2_events.arn
        Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.ec2_events.arn } }
      },
      # The kernel trusts this queue's bodies: nobody else in the account may
      # write to it, whatever their identity policy says.
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.ec2_events.arn
        Condition = { ArnNotEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.ec2_events.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.kernel_only_sqs_consume
        Resource  = aws_sqs_queue.ec2_events.arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.ec2_events.arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.ec2_events.arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

# EC2 events carry no tags, so the rule sees every instance in the region;
# the kernel acks events for instances it does not know.
resource "aws_cloudwatch_event_rule" "ec2_events" {
  name = "${local.name}-ec2-events"
  event_pattern = jsonencode({
    source = ["aws.ec2"]
    "$or" = [
      { "detail-type" = ["EC2 Instance State-change Notification"], detail = { state = ["stopping", "stopped", "shutting-down", "terminated"] } },
      { "detail-type" = ["EC2 Spot Instance Interruption Warning"] },
    ]
  })
  tags = local.tags
}

resource "aws_cloudwatch_event_target" "ec2_events" {
  rule      = aws_cloudwatch_event_rule.ec2_events.name
  target_id = "ec2-events"
  arn       = aws_sqs_queue.ec2_events.arn
}

# GitHub webhooks (github_webhook): the webhook function queues each delivery
# for runs-ond, which checks its signature.
resource "aws_sqs_queue" "webhooks_dlq" {
  count                     = local.github_webhook ? 1 : 0
  name                      = "${local.name}-webhooks-dlq"
  message_retention_seconds = 1209600
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "webhooks_dlq" {
  count     = local.github_webhook ? 1 : 0
  queue_url = aws_sqs_queue.webhooks_dlq[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.webhooks_dlq[0].arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_dlq_actions
        Resource  = aws_sqs_queue.webhooks_dlq[0].arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_sqs_queue" "webhooks" {
  count                     = local.github_webhook ? 1 : 0
  name                      = "${local.name}-webhooks"
  message_retention_seconds = 86400
  redrive_policy            = jsonencode({ deadLetterTargetArn = aws_sqs_queue.webhooks_dlq[0].arn, maxReceiveCount = 5 })
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "webhooks" {
  count     = local.github_webhook ? 1 : 0
  queue_url = aws_sqs_queue.webhooks[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.webhooks[0].arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.webhooks[0].arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.kernel_only_sqs_consume
        Resource  = aws_sqs_queue.webhooks[0].arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.webhooks[0].arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.webhooks[0].arn
        Condition = local.other_stack_condition
      },
    ]
  })
}
