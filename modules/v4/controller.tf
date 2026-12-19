# The controller: runs-ond as one Fargate task. A deployment starts the new
# task beside the old one; once it is healthy, ECS stops the old one, which
# gives the lease back on SIGTERM (aws_ecs_service.controller).

resource "aws_cloudwatch_log_group" "controller" {
  name              = "/runs-on/${local.name}/controller"
  retention_in_days = 30
  tags              = local.tags
}

# sandboxd's own log (sandbox.LogGroup), one stream per instance and log;
# the sandbox API's sandboxes' apart, which the operator and the logs reader read.
resource "aws_cloudwatch_log_group" "sandboxes" {
  name              = "/runs-on/${local.name}/sandboxes"
  retention_in_days = 7
  tags              = local.tags
}

# Lambda MicroVMs' consoles (pkg/sandbox/microvm), one stream per MicroVM,
# and their image builds (microvm.Builder).
resource "aws_cloudwatch_log_group" "microvms" {
  count             = local.microvm ? 1 : 0
  name              = "/runs-on/${local.name}/sandboxes/microvms"
  retention_in_days = 7
  tags              = local.tags
}

resource "aws_cloudwatch_log_group" "microvm_images" {
  count             = local.microvm ? 1 : 0
  name              = "/runs-on/${local.name}/microvm-images"
  retention_in_days = 30
  tags              = local.tags
}

moved {
  from = aws_cloudwatch_log_group.microvms
  to   = aws_cloudwatch_log_group.microvms[0]
}
moved {
  from = aws_cloudwatch_log_group.microvm_images
  to   = aws_cloudwatch_log_group.microvm_images[0]
}

resource "aws_cloudwatch_log_group" "api_sandboxes" {
  count             = local.sandbox ? 1 : 0
  name              = "/runs-on/${local.name}/sandboxes/api"
  retention_in_days = 7
  tags              = local.tags
}

# Container Insights off, whatever the account's default: its metrics are
# billed per metric, and nothing in RunsOn reads them.
resource "aws_ecs_cluster" "this" {
  name = local.name
  setting {
    name  = "containerInsights"
    value = "disabled"
  }
  tags = local.tags
}

resource "aws_iam_role" "controller_execution" {
  name_prefix          = "${substr(local.name, 0, 16)}-controller-execution-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["ecs-tasks"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "controller_execution" {
  role       = aws_iam_role.controller_execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# The collector's headers, which ECS gives the controller as
# RUNS_ON_OTEL_HEADERS; the controller passes them to the sandboxes, and
# restarts when the secret changes.
locals {
  otel_headers = var.otel.endpoint != "" && nonsensitive(var.otel_headers != "")
}

resource "aws_secretsmanager_secret" "otel_headers" {
  count       = local.otel_headers ? 1 : 0
  name        = "runs-on/${local.name}/otel-headers"
  description = "${local.name}: the OTLP collector's headers (otel_headers)"
  tags        = local.tags
}

resource "aws_secretsmanager_secret_version" "otel_headers" {
  count         = local.otel_headers ? 1 : 0
  secret_id     = aws_secretsmanager_secret.otel_headers[0].id
  secret_string = var.otel_headers
}

resource "aws_iam_role_policy" "controller_execution_otel" {
  count = local.otel_headers ? 1 : 0
  name  = "otel-headers"
  role  = aws_iam_role.controller_execution.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.otel_headers[0].arn }]
  })
}

resource "aws_security_group" "controller" {
  name_prefix = "${local.name}-controller-"
  description = "${local.name} controller: outbound only"
  vpc_id      = local.vpc_id
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = local.tags
  lifecycle {
    create_before_destroy = true
  }
}

# The stack's config (variables.tf), which the controller reads from the
# bucket and watches (cmd/runs-ond/config.go): an object, not a parameter,
# which holds 8 KB at most. etag shows a change made elsewhere in the plan, and
# managed-by makes roc stack config apply refuse one without --force
# (cli/internal/cli/config_cmds.go). Without it, the config is roc's. count
# reads whether the input is set, never its content: a config may name
# resources of the same plan (a security group for a fleet's egress), and is
# then unknown until that plan applies (tests/fixtures/computed-policy-arns).
resource "aws_s3_object" "config" {
  count        = var.config == null ? 0 : 1
  bucket       = aws_s3_bucket.substrate.id
  key          = "config/stack.yml"
  content      = var.config.content
  content_type = "application/yaml"
  etag         = md5(var.config.content)
  metadata = {
    "managed-by" = "terraform"
  }
}

locals {
  controller_subnet_ids = length(var.network.controller_subnet_ids) > 0 ? var.network.controller_subnet_ids : var.network.private == "only" ? local.private_subnet_ids : []
}

locals {
  controller_size = split("/", var.controller.size)

  # The stack's settings (cmd/runs-ond stackKeys): a change makes a new task
  # definition, so the controller restarts with it.
  stack_settings = {
    Env                           = var.env
    Products                      = join(",", var.products)
    GitHubOrganization            = var.github.organization
    GitHubEnterprise              = var.github.enterprise
    GitHubUrl                     = var.github.url
    GitHubAppSecretArn            = local.app_secret_arn
    GitHubAppSetupUrl             = local.make_app ? aws_lambda_function_url.setup[0].function_url : ""
    RootVolumeGiB                 = tostring(var.runners.root_volume_gib)
    EncryptEbs                    = tostring(var.runners.encrypt_ebs)
    SpotCircuitBreaker            = var.runners.spot_circuit_breaker
    TableName                     = aws_dynamodb_table.state.name
    BucketName                    = aws_s3_bucket.substrate.id
    CacheBucketName               = aws_s3_bucket.cache.id
    CacheBrokerFunction           = aws_lambda_function.cache_broker.function_name
    RoleId                        = aws_iam_role.instance.unique_id
    IsolatedRoleId                = local.sandbox ? aws_iam_role.isolated[0].unique_id : ""
    AgentRoleId                   = local.agents ? aws_iam_role.agent[0].unique_id : ""
    MicrovmRoleArn                = local.microvm ? aws_iam_role.microvm[0].arn : ""
    MicrovmRoleId                 = local.microvm ? aws_iam_role.microvm[0].unique_id : ""
    MicrovmBuildRoleArn           = local.microvm ? aws_iam_role.microvm_build[0].arn : ""
    IsolatedMicrovmRoleArn        = local.sandbox_microvm ? aws_iam_role.isolated_microvm[0].arn : ""
    IsolatedMicrovmRoleId         = local.sandbox_microvm ? aws_iam_role.isolated_microvm[0].unique_id : ""
    IsolatedInstanceProfileArn    = local.sandbox ? aws_iam_instance_profile.isolated[0].arn : ""
    AgentInstanceProfileArn       = local.agents ? aws_iam_instance_profile.agent[0].arn : ""
    AssignablePolicies            = join(",", var.iam.assignable_policy_arns)
    RolePath                      = local.own_roles_path
    RunnerRolePolicies            = join(",", local.runner_role_policies)
    SandboxRolePolicies           = join(",", local.sandbox_role_policies)
    AgentRolePolicies             = join(",", local.agent_role_policies)
    MicrovmRolePolicies           = join(",", local.microvm_role_policies)
    IsolatedMicrovmRolePolicies   = join(",", local.isolated_microvm_role_policies)
    HostGuestRolePolicies         = join(",", local.host_guest_role_policies)
    IsolatedHostGuestRoleArn      = local.sandbox_byoc ? aws_iam_role.isolated_host_guest[0].arn : ""
    IsolatedHostGuestRoleId       = local.sandbox_byoc ? aws_iam_role.isolated_host_guest[0].unique_id : ""
    IsolatedHostGuestRolePolicies = join(",", local.isolated_host_guest_role_policies)
    AgentHostGuestRoleArn         = local.agents_byoc ? aws_iam_role.agent_host_guest[0].arn : ""
    AgentHostGuestRoleId          = local.agents_byoc ? aws_iam_role.agent_host_guest[0].unique_id : ""
    AgentHostGuestRolePolicies    = join(",", local.agent_host_guest_role_policies)
    PermissionsBoundary           = var.iam.permissions_boundary == null ? "" : var.iam.permissions_boundary
    # The isolated sandboxes' default group; a fleet's egress.security_groups replace it.
    IsolatedSecurityGroupIds     = local.isolated ? aws_security_group.isolated[0].id : ""
    EfsFileSystemId              = local.efs_id
    AgentQueueUrl                = aws_sqs_queue.agent_events.id
    Ec2QueueUrl                  = aws_sqs_queue.ec2_events.id
    WebhooksQueueUrl             = local.github_webhook ? aws_sqs_queue.webhooks[0].id : ""
    SandboxQueueUrl              = local.sandbox ? aws_sqs_queue.sandbox_requests[0].id : ""
    LaunchTemplateId             = aws_launch_template.linux.id
    LaunchTemplateVersion        = tostring(aws_launch_template.linux.latest_version)
    WindowsLaunchTemplateId      = aws_launch_template.windows.id
    WindowsLaunchTemplateVersion = tostring(aws_launch_template.windows.latest_version)
    SubnetIds                    = join(",", local.public_subnet_ids)
    PrivateSubnetIds             = join(",", local.private_subnet_ids)
    PrivateMode                  = var.network.private
    NetworkFirewall              = tostring(local.own_firewall)
    RunnerCustomTags             = join(",", [for k, v in var.runners.custom_tags : "${k}=${v}"])
    CostAllocationTag            = var.runners.cost_allocation_tag
    MandatoryExtras              = join("+", var.runners.mandatory_extras)
    LogLevel                     = var.controller.log_level
    CostReports                  = local.cost_reports
    AlarmTopicArn                = aws_sns_topic.alarms.arn
    WafIpSetArns                 = join(",", [for s in aws_wafv2_ip_set.webhooks : s.arn])
    WebhookUrl                   = local.webhook_url
    OtelEndpoint                 = var.otel.endpoint
    OtelHeadersSecret            = local.otel_headers ? aws_secretsmanager_secret.otel_headers[0].arn : ""
    OtelTemporality              = var.otel.temporality
    OtelResourceAttributes       = join(",", [for k, v in var.otel.resource_attributes : "${k}=${replace(replace(v, "%", "%25"), ",", "%2C")}"])
    OtelController               = join("+", var.otel.controller)
    OtelSandboxes                = join("+", var.otel.sandboxes)
    CloudWatchMetrics            = tostring(local.cloudwatch_metrics)
    HostsCaKeyId                 = var.byoc ? aws_kms_key.hosts_ca[0].key_id : ""
    HostsProfileArn              = var.byoc ? aws_rolesanywhere_profile.hosts[0].arn : ""
    HostRoleArn                  = var.byoc ? aws_iam_role.host[0].arn : ""
    HostRoleId                   = var.byoc ? aws_iam_role.host[0].unique_id : ""
    HostGuestRoleArn             = var.byoc ? aws_iam_role.host_guest[0].arn : ""
    HostGuestRoleId              = var.byoc ? aws_iam_role.host_guest[0].unique_id : ""
    HostEventsQueueUrl           = var.byoc ? aws_sqs_queue.host_events[0].id : ""
    ControllerRoleArn            = var.byoc ? aws_iam_role.kernel.arn : ""
    ControllerRoleId             = var.byoc ? aws_iam_role.kernel.unique_id : ""
    EcrCacheUri                  = aws_ecr_repository.cache.repository_url
    PullThroughPrefixes          = join(",", var.runners.pull_through_prefixes)
    DockerHubPrefix              = var.runners.docker_hub_prefix
  }
}

resource "aws_ecs_task_definition" "controller" {
  family                   = "${local.name}-controller"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.controller_size[0]
  memory                   = local.controller_size[1]
  execution_role_arn       = aws_iam_role.controller_execution.arn
  task_role_arn            = aws_iam_role.kernel.arn
  runtime_platform {
    cpu_architecture        = "ARM64"
    operating_system_family = "LINUX"
  }
  container_definitions = jsonencode([{
    name                   = "runs-ond"
    image                  = var.controller_image
    essential              = true
    readonlyRootFilesystem = true
    stopTimeout            = 120 # adapters close their sessions, the kernel its lease
    command                = ["-stack", local.name]
    # runs-ond watches its config itself and restarts with a new one
    # (cmd/runs-ond/inputs.go): the task definition does not carry it.
    environment = concat(
      [{ name = "AWS_REGION", value = local.region }],
      [for k, v in local.stack_settings : { name = "RUNS_ON_STACK_${k}", value = v }],
    )
    secrets = local.otel_headers ? [{ name = "RUNS_ON_OTEL_HEADERS", valueFrom = aws_secretsmanager_secret.otel_headers[0].arn }] : []
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.controller.name
        awslogs-region        = local.region
        awslogs-stream-prefix = "runs-ond"
      }
    }
    # The one writable place, on the task's ephemeral storage: the
    # claude_code agent's orchestrator and its files (pkg/claudecode).
    mountPoints = [{ sourceVolume = "tmp", containerPath = "/tmp" }]
    }, {
    # The health check, in a container of its own: a probe started in
    # runs-ond's carries the container's environment (the task role's
    # credentials URI) where the claude_code agent's orchestrator could
    # read it. The controller answers for itself (the image has no shell)
    # over the task's loopback: healthy once it has checked its start, or
    # when no other controller holds the stack's lease. The service's
    # deployment waits for it before it stops the task that serves.
    name                   = "health"
    image                  = var.controller_image
    essential              = true
    readonlyRootFilesystem = true
    command                = ["-health-container"]
    healthCheck            = { command = ["CMD", "/runs-ond", "-healthy"], interval = 5, timeout = 5, retries = 3, startPeriod = 60 }
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.controller.name
        awslogs-region        = local.region
        awslogs-stream-prefix = "health"
      }
    }
  }])
  volume {
    name = "tmp"
  }
  tags = local.tags
}

resource "aws_ecs_service" "controller" {
  name            = "controller"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.controller.arn
  launch_type     = "FARGATE"
  desired_count   = var.controller.maintenance_mode ? 0 : 1
  # One controller serves; a deployment starts the next one beside it, and
  # stops it once that one is healthy (healthCheck above): the stack is
  # without a controller for the seconds the lease takes to pass, and a
  # start that fails stops nothing and is rolled back.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    # GitHub and the AWS APIs: through a public IP in public subnets, or a
    # NAT: yours in network.controller_subnet_ids, or the private subnets' with
    # network.private = "only".
    assign_public_ip = length(local.controller_subnet_ids) == 0
    subnets          = length(local.controller_subnet_ids) == 0 ? local.public_subnet_ids : local.controller_subnet_ids
    security_groups  = concat([aws_security_group.controller.id], var.network.controller_security_group_ids)
  }
  propagate_tags = "SERVICE"
  tags           = local.tags
  # The teardown: a destroy stops the controller before it tears the stack
  # down, and the invocation waits for the network the task pulls its image
  # and reaches GitHub through (lambdas.tf). Nothing mounts the file system
  # before its policy is set (storage.tf).
  # aws_s3_object.config: with a config, the first controller starts on it,
  # not on the first-boot default it would make, then restart for.
  depends_on = [aws_iam_role_policy.kernel, aws_iam_role_policy_attachment.kernel_runner_roles, aws_iam_role_policy_attachment.kernel_microvm, aws_lambda_invocation.teardown, aws_efs_file_system_policy.this, aws_s3_object.config]
}
