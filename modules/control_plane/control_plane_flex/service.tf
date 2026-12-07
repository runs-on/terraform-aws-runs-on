# ECS worker service for RunsOn Flex control plane

locals {
  # Also read by the setup Lambda for its status page.
  runtime_cluster_name = var.stack_name
  runtime_service_name = "flexd"
  # Dedicated control plane subnets win over private_mode and never get a public IP.
  service_default_subnet_ids = local.runtime.private_mode == "false" ? var.network.public_subnet_ids : var.network.private_subnet_ids
  service_subnet_ids         = length(local.runtime.subnet_ids) > 0 ? local.runtime.subnet_ids : local.service_default_subnet_ids
  service_assign_public_ip   = length(local.runtime.subnet_ids) == 0 && local.runtime.private_mode == "false"
  # Dedicated control plane security groups replace the runner groups on the service.
  service_security_group_ids = length(local.runtime.security_group_ids) > 0 ? local.runtime.security_group_ids : var.network.security_group_ids
  flex_control_plane_extra_execution_role_statements = local.runtime.otel_exporter_headers != "" ? [
    {
      Effect = "Allow"
      Action = [
        "ssm:GetParameters",
      ]
      Resource = "arn:${local.partition}:ssm:${var.region}:${var.account_id}:parameter/${var.stack_name}/secrets/otel-exporter-headers"
    },
  ] : []

  flex_control_plane_extra_policy_statements = concat(local.messaging_kms_statements, [
    {
      Effect = "Allow"
      Action = [
        "ce:GetCostAndUsage",
        "ce:UpdateCostAllocationTagsStatus",
        "cloudwatch:GetMetricData",
        "cloudwatch:DescribeAlarms",
        "cloudtrail:LookupEvents",
      ]
      Resource = "*"
    },
    {
      Effect = "Allow"
      Action = [
        "sns:ListSubscriptionsByTopic",
      ]
      Resource = module.alerts.topic_arn
    },
    {
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = "arn:${local.partition}:ssm:${var.region}:${var.account_id}:parameter/${var.stack_name}/license-key"
    },
    {
      Effect = "Allow"
      Action = [
        "ssm:PutParameter",
        "ssm:GetParameter",
        "ssm:GetParameters",
      ]
      Resource = aws_ssm_parameter.license_status.arn
    },
    {
      # The daily cost report records whether costs are non-zero, and the
      # cost allocation tag alert reads it back.
      Effect = "Allow"
      Action = [
        "ssm:PutParameter",
        "ssm:GetParameter",
      ]
      Resource = "arn:${local.partition}:ssm:${var.region}:${var.account_id}:parameter/${var.stack_name}/costs/non-zero"
    },
    {
      Effect = "Allow"
      Action = [
        "secretsmanager:GetSecretValue",
      ]
      Resource = compact([
        aws_secretsmanager_secret.runs_on_stack_config.arn,
        aws_secretsmanager_secret.runs_on_github_apps.arn,
      ])
    },
    {
      Effect = "Allow"
      Action = [
        "sns:Publish",
      ]
      Resource = module.alerts.topic_arn
    },
    {
      Effect = "Allow"
      Action = [
        "sqs:SendMessage",
        "sqs:ReceiveMessage",
        "sqs:ChangeMessageVisibility",
        "sqs:DeleteMessage",
        "sqs:GetQueueAttributes",
      ]
      Resource = [
        aws_sqs_queue.webhooks.arn,
        aws_sqs_queue.system.arn,
        aws_sqs_queue.events.arn,
      ]
    },
    {
      Effect = "Allow"
      Action = [
        "dynamodb:PutItem",
        "dynamodb:GetItem",
        "dynamodb:BatchGetItem",
        "dynamodb:UpdateItem",
        "dynamodb:DeleteItem",
      ]
      Resource = aws_dynamodb_table.locks.arn
    },
    {
      Effect = "Allow"
      Action = [
        "dynamodb:PutItem",
        "dynamodb:GetItem",
        "dynamodb:BatchGetItem",
        "dynamodb:UpdateItem",
        "dynamodb:Query",
        "dynamodb:Scan",
      ]
      Resource = [
        aws_dynamodb_table.workflow_jobs.arn,
        "${aws_dynamodb_table.workflow_jobs.arn}/index/reconcile-index",
        "${aws_dynamodb_table.workflow_jobs.arn}/index/pending-work-index",
        "${aws_dynamodb_table.workflow_jobs.arn}/index/daily-activity-index",
      ]
    },
  ])
}

module "runtime" {
  source = "../runtime"

  region     = var.region
  account_id = var.account_id
  partition  = local.partition
  stack_name = var.stack_name

  cluster_name                    = local.runtime_cluster_name
  container_insights_enabled      = local.runtime.container_insights
  service_name                    = local.runtime_service_name
  task_definition_family          = "${var.stack_name}-flexd"
  execution_role_name             = "${var.stack_name}-flex-execution-role"
  task_role_name                  = "${var.stack_name}-flex-role"
  task_policy_name                = "RunsOnFlexPermissions"
  permission_boundary_arn         = var.permission_boundary_arn
  runner_instance_role_arn        = var.compute.runner_iam.role_arn
  cache_bucket_arn                = var.extras.cache.bucket_arn
  ebs_encryption_key_id           = local.runner.ebs_encryption_key_id
  extra_execution_role_statements = local.flex_control_plane_extra_execution_role_statements
  extra_task_role_statements      = local.flex_control_plane_extra_policy_statements
  task_role_managed_policy_arns   = compact(local.runtime.custom_policy_arns)
  log_group_name                  = local.worker_log_group_name
  log_retention_days              = local.control_plane_log_retention_days
  cpu                             = local.app_size_config.cpu
  memory                          = local.app_size_config.memory
  desired_count                   = local.runtime.maintenance_mode ? 0 : 1
  capacity_provider               = local.runtime.capacity_provider
  force_new_deployment            = local.runtime.force_new_deployment
  assign_public_ip                = local.service_assign_public_ip
  security_group_ids              = local.service_security_group_ids
  subnet_ids                      = local.service_subnet_ids
  runner_subnet_ids               = concat(var.network.public_subnet_ids, var.network.private_subnet_ids)
  tags                            = local.common_tags
  container_definitions = [
    {
      name        = "flexd"
      image       = local.runtime.ecr_repository_url != "" ? local.runtime.ecr_repository_url : local.runtime.image
      essential   = true
      entryPoint  = ["/app/dist/flexd"]
      stopTimeout = 30
      environment = [
        for key, value in merge(
          local.base_env_vars,
          {
            RUNS_ON_GITHUB_APPS_SECRET_ARN = aws_secretsmanager_secret.runs_on_github_apps.arn
          },
          ) : {
          name  = key
          value = value
        }
      ]
      secrets = concat(
        local.runtime.otel_exporter_headers != "" ? [
          {
            name      = "OTEL_EXPORTER_OTLP_HEADERS"
            valueFrom = aws_ssm_parameter.otel_exporter_headers[0].arn
          }
        ] : [],
      )
      healthCheck = {
        command     = ["CMD", "/app/dist/healthprobe"]
        interval    = 5
        timeout     = 5
        retries     = 3
        startPeriod = 240
      }
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = local.worker_log_group_name
          awslogs-region        = var.region
          awslogs-stream-prefix = "flexd"
        }
      }
    },
  ]

  # flexd is a single task that consumes the webhook and events queues. With
  # the runtime default of 0, ECS stops the old task before the new one is
  # healthy, and queues back up for the minute or so each deploy takes. Keep the
  # old task until its replacement is healthy; deployment_maximum_percent = 200
  # already allows both to run during the rollover.
  deployment_minimum_healthy_percent = 100

  depends_on = [
    aws_lambda_invocation.stack_config_materializer,
  ]
}
