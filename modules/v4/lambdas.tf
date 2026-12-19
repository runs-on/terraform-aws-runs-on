# The functions, from lambdas/*.py: the stack inlines them (make
# cloudformation-sync), and lambdas/dist holds them zipped
# (scripts/package-terraform-lambdas.py). Each holds no secret but the setup
# page's access to the App secret, which it writes once.

locals {
  lambda_basic = "arn:${local.partition}:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
  lambda_zip   = { for f in ["webhooks", "setup", "sandbox-api", "resolver", "teardown", "board"] : f => "${path.module}/lambdas/dist/${f}.zip" }

  cache_broker_name = "${local.name}-cache-broker"
  cache_broker_zip  = "${path.module}/lambdas/dist/cache-credential-broker.zip"
  # sts:RoleSessionName is only in AssumeRole's request context: TagSession
  # gets the tag conditions alone.
  cache_broker_tags = {
    StringEquals                = { "aws:RequestTag/runs-on-cache-brokered" = "true" }
    StringLike                  = { "aws:RequestTag/runs-on-cache-repository" = "*/*" }
    "ForAllValues:StringEquals" = { "aws:TagKeys" = ["runs-on-cache-brokered", "runs-on-cache-repository"] }
  }
  cache_broker_assume = merge(local.cache_broker_tags, {
    StringLike = { "aws:RequestTag/runs-on-cache-repository" = "*/*", "sts:RoleSessionName" = "runs-on-cache-i-*" }
  })

  identity_broker_name = "${local.name}-identity"
  identity_broker_zip  = "${path.module}/lambdas/dist/identity-broker.zip"
  identity_broker_tags = {
    "ForAllValues:StringEquals" = { "aws:TagKeys" = ["runs-on-user"] }
    StringLike                  = { "aws:RequestTag/runs-on-user" = "claude:*" }
  }
  # The session's name says who it is to the sandbox API, which sees no tags
  # (sts:RoleSessionName is only in AssumeRole's request context).
  identity_broker_assume = merge(local.identity_broker_tags, {
    StringLike = { "aws:RequestTag/runs-on-user" = "claude:*", "sts:RoleSessionName" = "claude.*" }
  })
}

# --- Cache credential broker (v3's EnableCacheIsolation, always on): a sandbox's Magic
# Cache and git cache send it the job's runtime token, signed by GitHub, with
# a presigned proof of their instance role session; it answers with a session
# of the instance role limited to the token's repository and cache scopes.
# It checks tokens against the keys runs-ond copies to the cache bucket.

resource "aws_iam_role" "cache_broker" {
  name_prefix          = "${substr(local.name, 0, 15)}-cache-broker-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "cache_broker" {
  role       = aws_iam_role.cache_broker.name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "cache_broker" {
  name = "jwks"
  role = aws_iam_role.cache_broker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = "s3:GetObject"
      Resource = [
        "${aws_s3_bucket.cache.arn}/agents/github-jwks.json",
        "${aws_s3_bucket.cache.arn}/agents/broker-config.json",
        "${aws_s3_bucket.cache.arn}/runners/cache-bindings/*",
      ]
    }]
  })
}

# Apart from the role: the instance role's trust names this role.
resource "aws_iam_role_policy" "cache_broker_assume" {
  name = "assume-instance-role"
  role = aws_iam_role.cache_broker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "sts:AssumeRole", Resource = aws_iam_role.instance.arn, Condition = local.cache_broker_assume },
      { Effect = "Allow", Action = "sts:TagSession", Resource = aws_iam_role.instance.arn, Condition = local.cache_broker_tags },
    ]
  })
}

resource "aws_cloudwatch_log_group" "cache_broker" {
  name              = "/runs-on/${local.name}/cache-broker"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "cache_broker" {
  function_name    = local.cache_broker_name
  runtime          = "nodejs24.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 30
  role             = aws_iam_role.cache_broker.arn
  filename         = local.cache_broker_zip
  source_code_hash = filebase64sha256(local.cache_broker_zip)
  environment {
    variables = {
      CACHE_BUCKET_ARN        = aws_s3_bucket.cache.arn
      RUNNER_ROLE_ARN         = aws_iam_role.instance.arn
      RUNNER_ROLE_NAME_PREFIX = "${local.name}.${local.region}.ci."
      GUEST_ROLE_ARN          = var.byoc ? aws_iam_role.host_guest[0].arn : ""
      GITHUB_ENTERPRISE_URL   = var.github.url == "https://github.com" ? "" : var.github.url
      GITHUB_TOKEN_ISSUER     = ""
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.cache_broker.name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.cache_broker, aws_iam_role_policy.cache_broker_assume]
}

# --- Per-user vault identity broker: verifies a Claude Code session token,
# pins the calling sandbox to that person, and mints a tagged UserRole session
# whose DynamoDB access is restricted to user#<runs-on-user>.

resource "aws_iam_role" "user" {
  name_prefix          = "${substr(local.name, 0, 30)}-user-"
  path                 = local.iam_path
  max_session_duration = 3600
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Principal = { AWS = aws_iam_role.identity_broker.arn }, Action = "sts:AssumeRole", Condition = local.identity_broker_assume },
      { Effect = "Allow", Principal = { AWS = aws_iam_role.identity_broker.arn }, Action = "sts:TagSession", Condition = local.identity_broker_tags },
    ]
  })
  tags = local.tags
}

resource "aws_iam_role_policy" "user" {
  name = "vault"
  role = aws_iam_role.user.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "dynamodb:GetItem",
        "dynamodb:PutItem",
        "dynamodb:UpdateItem",
        "dynamodb:DeleteItem",
        "dynamodb:Query",
        "dynamodb:ConditionCheckItem",
      ]
      Resource  = aws_dynamodb_table.vault.arn
      Condition = { "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["user#$${aws:PrincipalTag/runs-on-user}"] } }
    }]
  })
}

resource "aws_iam_role" "identity_broker" {
  name_prefix          = "${substr(local.name, 0, 19)}-identity-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "identity_broker" {
  role       = aws_iam_role.identity_broker.name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "identity_broker" {
  name = "identity"
  role = aws_iam_role.identity_broker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.cache.arn}/agents/identity-config.json"
      },
      {
        Effect    = "Allow"
        Action    = "dynamodb:PutItem"
        Resource  = aws_dynamodb_table.vault.arn
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["pin#*"] } }
      },
    ]
  })
}

# Apart from the role: aws_iam_role.user's trust names this role.
resource "aws_iam_role_policy" "identity_broker_assume" {
  name = "assume-user-role"
  role = aws_iam_role.identity_broker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "sts:AssumeRole", Resource = aws_iam_role.user.arn, Condition = local.identity_broker_assume },
      { Effect = "Allow", Action = "sts:TagSession", Resource = aws_iam_role.user.arn, Condition = local.identity_broker_tags },
    ]
  })
}

resource "aws_cloudwatch_log_group" "identity_broker" {
  name              = "/runs-on/${local.name}/identity"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "identity_broker" {
  function_name    = local.identity_broker_name
  runtime          = "nodejs24.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 30
  role             = aws_iam_role.identity_broker.arn
  filename         = local.identity_broker_zip
  source_code_hash = filebase64sha256(local.identity_broker_zip)
  environment {
    variables = {
      CACHE_BUCKET_ARN       = aws_s3_bucket.cache.arn
      VAULT_TABLE_NAME       = aws_dynamodb_table.vault.name
      USER_ROLE_ARN          = aws_iam_role.user.arn
      AGENT_ROLE_ARN         = local.agents ? aws_iam_role.agent[0].arn : ""
      AGENT_ROLE_NAME_PREFIX = "${local.name}.${local.region}.agent."
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.identity_broker.name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.identity_broker, aws_iam_role_policy.identity_broker_assume]
}

# --- Webhooks (github_webhook): a function URL queues each GitHub delivery
# (the signature headers and the raw body) for runs-ond, which checks the
# signature. It shares the account's unreserved Lambda concurrency:
# enable_waf keeps all but GitHub out.

resource "aws_iam_role" "webhooks" {
  count                = local.github_webhook ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 20)}-webhook-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "webhooks" {
  count      = local.github_webhook ? 1 : 0
  role       = aws_iam_role.webhooks[0].name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "webhooks" {
  count = local.github_webhook ? 1 : 0
  name  = "enqueue"
  role  = aws_iam_role.webhooks[0].id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.webhooks[0].arn }]
  })
}

resource "aws_cloudwatch_log_group" "webhooks" {
  count             = local.github_webhook ? 1 : 0
  name              = "/runs-on/${local.name}/webhooks"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "webhooks" {
  count            = local.github_webhook ? 1 : 0
  function_name    = "${local.name}-webhooks"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 1024 # A burst starts new environments: at 128 MB a cold one adds about 1 s to its job's start
  timeout          = 10
  role             = aws_iam_role.webhooks[0].arn
  filename         = local.lambda_zip["webhooks"]
  source_code_hash = filebase64sha256(local.lambda_zip["webhooks"])
  environment {
    variables = { QUEUE_URL = aws_sqs_queue.webhooks[0].id }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.webhooks[0].name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.webhooks]
}

resource "aws_lambda_function_url" "webhooks" {
  # checkov:skip=CKV_AWS_258:GitHub webhooks cannot send AWS auth; runs-ond verifies X-Hub-Signature-256.
  count              = local.github_webhook && !local.waf ? 1 : 0
  function_name      = aws_lambda_function.webhooks[0].function_name
  authorization_type = "NONE"
}

resource "aws_lambda_permission" "webhooks_url" {
  # checkov:skip=CKV_AWS_301:GitHub webhooks cannot send AWS auth; runs-ond verifies X-Hub-Signature-256.
  count                  = local.github_webhook && !local.waf ? 1 : 0
  function_name          = aws_lambda_function.webhooks[0].function_name
  action                 = "lambda:InvokeFunctionUrl"
  principal              = "*"
  function_url_auth_type = "NONE"
  # One change at a time: Lambda refuses a policy change while another is in
  # flight (409 ResourceConflictException), and the function URL adds its own
  # permissions when authorization_type is NONE.
  depends_on = [aws_lambda_function_url.webhooks]
}

resource "aws_lambda_permission" "webhooks_invoke" {
  # checkov:skip=CKV_AWS_301:GitHub webhooks cannot send AWS auth; runs-ond verifies X-Hub-Signature-256.
  count                    = local.github_webhook && !local.waf ? 1 : 0
  function_name            = aws_lambda_function.webhooks[0].function_name
  action                   = "lambda:InvokeFunction"
  principal                = "*"
  invoked_via_function_url = true
  depends_on               = [aws_lambda_permission.webhooks_url]
}

# --- The stack's own GitHub App (make_app): the stack's page registers an
# App from a manifest in github_organization, keeps it only when that
# organization owns it and it matches the manifest, stores it here in v3's
# format, and signals the controller via CTL#app.

resource "aws_secretsmanager_secret" "app" {
  count       = local.make_app ? 1 : 0
  name_prefix = "${local.name}-github-app-"
  description = "The GitHub App of ${local.name}, written by its setup page"
  tags        = local.tags
}

resource "aws_secretsmanager_secret_version" "app" {
  count         = local.make_app ? 1 : 0
  secret_id     = aws_secretsmanager_secret.app[0].id
  secret_string = "{}"
  lifecycle {
    ignore_changes = [secret_string] # the setup page writes the App
  }
}

# --- The stack's page (every stack): the App's creation (make_app), then the
# status page, which reads the controller's status row and checks the
# stack's AWS side.

resource "aws_iam_role" "setup" {
  name_prefix          = "${substr(local.name, 0, 22)}-setup-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "setup" {
  role       = aws_iam_role.setup.name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "setup" {
  name = "setup"
  role = aws_iam_role.setup.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      # One conditional per statement: the two differ in shape (Condition),
      # and a conditional's branches must have one type.
      local.make_app ? [
        { Effect = "Allow", Action = "secretsmanager:PutSecretValue", Resource = aws_secretsmanager_secret.app[0].arn },
      ] : [],
      local.make_app ? [
        {
          Effect    = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem"], Resource = aws_dynamodb_table.state.arn
          Condition = { "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["CTL#app"] } }
        },
      ] : [],
      [
        { Effect = "Allow", Action = "ecs:DescribeServices", Resource = "arn:${local.partition}:ecs:${local.region}:${local.account}:service/${local.name}/controller" },
        {
          Effect    = "Allow", Action = "dynamodb:GetItem", Resource = aws_dynamodb_table.state.arn
          Condition = { "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["CTL#lease", "CTL#status", "CTL#waiting", "CTL#fleets"] } }
        },
        { Effect = "Allow", Action = "sns:ListSubscriptionsByTopic", Resource = aws_sns_topic.alarms.arn },
        # Neither takes a resource narrower than "*".
        { Effect = "Allow", Action = ["cloudwatch:DescribeAlarms", "servicequotas:GetServiceQuota"], Resource = "*" },
        # The account's Spot, Auto Scaling and Roles Anywhere service-linked
        # roles (runs-ond makes them at start), also by their names alone: IAM
        # may match a missing role so, and refuse instead of answering
        # NoSuchEntity.
        {
          Effect = "Allow", Action = "iam:GetRole"
          Resource = concat(
            values(local.service_role_arns),
            [for r in values(local.service_roles) : "arn:${local.partition}:iam::${local.account}:role/${r.name}"],
          )
        },
      ],
      # The file system's policy (efs).
      var.efs == null ? [] : [{ Effect = "Allow", Action = "elasticfilesystem:DescribeFileSystemPolicy", Resource = local.efs_arn }],
    )
  })
}

locals {
  service_roles = {
    spot          = { service = "spot.amazonaws.com", name = "AWSServiceRoleForEC2Spot" }
    autoscaling   = { service = "autoscaling.amazonaws.com", name = "AWSServiceRoleForAutoScaling" }
    rolesanywhere = { service = "rolesanywhere.amazonaws.com", name = "AWSServiceRoleForRolesAnywhere" }
  }
  service_role_arns = {
    for k, r in local.service_roles : k => "arn:${local.partition}:iam::${local.account}:role/aws-service-role/${r.service}/${r.name}"
  }
}

resource "aws_cloudwatch_log_group" "setup" {
  name              = "/runs-on/${local.name}/setup"
  retention_in_days = 30
  tags              = local.tags
}

resource "aws_lambda_function" "setup" {
  function_name    = "${local.name}-setup"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 256
  timeout          = 20
  role             = aws_iam_role.setup.arn
  filename         = local.lambda_zip["setup"]
  source_code_hash = filebase64sha256(local.lambda_zip["setup"])
  environment {
    variables = {
      SECRET_ARN      = local.make_app ? aws_secretsmanager_secret.app[0].arn : ""
      ORG             = var.github.organization
      ENTERPRISE      = var.github.enterprise
      GITHUB_URL      = var.github.url
      ENV             = var.env
      STACK           = local.name
      WEBHOOK_URL     = local.webhook_url
      PRODUCTS        = join(",", var.products)
      TABLE           = aws_dynamodb_table.state.name
      TOPIC           = aws_sns_topic.alarms.arn
      SLACK           = nonsensitive(var.alert_slack_webhook_url != "") ? "true" : ""
      DASHBOARD       = var.monitoring.cloudwatch_dashboard ? "${local.name}-${local.region}" : ""
      CONTROLLER_LOGS = aws_cloudwatch_log_group.controller.name
      STATUS_PAGE     = tostring(var.controller.status_page)
      BYOC            = var.byoc ? "true" : ""
      COST_TAG        = var.runners.cost_allocation_tag
      EFS             = local.efs_id
      DEPLOYED_WITH   = "Terraform"
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.setup.name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.setup, aws_secretsmanager_secret_version.app]
}

# The status page, or the App setup pages while a make_app stack has no App
# yet: with neither, the stack has no public setup URL.
resource "aws_lambda_function_url" "setup" {
  count              = local.setup_url ? 1 : 0
  function_name      = aws_lambda_function.setup.function_name
  authorization_type = "NONE"
}

resource "aws_lambda_permission" "setup_url" {
  count                  = local.setup_url ? 1 : 0
  function_name          = aws_lambda_function.setup.function_name
  action                 = "lambda:InvokeFunctionUrl"
  principal              = "*"
  function_url_auth_type = "NONE"
  # One change at a time: Lambda refuses a policy change while another is in
  # flight (409 ResourceConflictException), and the function URL adds its own
  # permissions when authorization_type is NONE.
  depends_on = [aws_lambda_function_url.setup]
}

resource "aws_lambda_permission" "setup_invoke" {
  count                    = local.setup_url ? 1 : 0
  function_name            = aws_lambda_function.setup.function_name
  action                   = "lambda:InvokeFunction"
  principal                = "*"
  invoked_via_function_url = true
  depends_on               = [aws_lambda_permission.setup_url]
}

# --- The sandbox API (sandbox): a function URL with IAM authentication. The
# function writes each request as an R#<id> row, reads them back for GET,
# and queues creates and deletes for runs-ond (pkg/sandboxapi).

resource "aws_sqs_queue" "sandbox_requests" {
  count                     = local.sandbox ? 1 : 0
  name                      = "${local.name}-sandbox-requests"
  message_retention_seconds = 345600
  redrive_policy            = jsonencode({ deadLetterTargetArn = aws_sqs_queue.dead_letters.arn, maxReceiveCount = 5 })
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "sandbox_requests" {
  count     = local.sandbox ? 1 : 0
  queue_url = aws_sqs_queue.sandbox_requests[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    # A request queued by anyone but the function would skip its checks and
    # name any owner, and only the kernel may consume the queue.
    Statement = [
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.sandbox_requests[0].arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.sandbox_api[0].arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.kernel_only_sqs_consume
        Resource  = aws_sqs_queue.sandbox_requests[0].arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.sandbox_requests[0].arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.sandbox_requests[0].arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_iam_role" "sandbox_api" {
  count                = local.sandbox ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 16)}-sandbox-api-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "sandbox_api" {
  count      = local.sandbox ? 1 : 0
  role       = aws_iam_role.sandbox_api[0].name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "sandbox_api" {
  count = local.sandbox ? 1 : 0
  name  = "sandbox-api"
  role  = aws_iam_role.sandbox_api[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = ["dynamodb:PutItem", "dynamodb:DeleteItem"], Resource = aws_dynamodb_table.state.arn
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["R#*", "I#*"] } } # requests, image definitions
      },
      {
        Effect    = "Allow", Action = ["dynamodb:GetItem", "dynamodb:BatchGetItem"], Resource = aws_dynamodb_table.state.arn
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["R#*", "SB#*", "I#*", "IS#*", "CTL#waiting", "CTL#fleets"] } }
      },
      {
        Effect    = "Allow", Action = "dynamodb:Query", Resource = "${aws_dynamodb_table.state.arn}/index/live"
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["R?", "R1?", "I?", "I1?"] } } # the shards R0..R15, I0..I15
      },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.sandbox_requests[0].arn },
      # Reaching API sandboxes for their owners (exec, cp, ssh, forward): Run
      # Command and Session Manager on their instances (group api-…) with
      # AWS's documents; and their output and exec chunks in the bucket (roc
      # sandbox run and exec).
      {
        Effect = "Allow", Action = ["ssm:StartSession", "ssm:SendCommand"], Resource = local.ssm_instances
        Condition = {
          StringEquals = { "ssm:resourceTag/runs-on-stack-name" = local.name }
          StringLike   = { "ssm:resourceTag/runs-on-group" = "api-*" }
          BoolIfExists = { "ssm:SessionDocumentAccessCheck" = "true" }
        }
      },
      {
        Effect = "Allow", Action = "ssm:StartSession"
        Resource = [
          "arn:${local.partition}:ssm:${local.region}::document/AWS-StartPortForwardingSession",
          "arn:${local.partition}:ssm:${local.region}::document/AWS-StartInteractiveCommand",
        ]
      },
      {
        Effect = "Allow", Action = "ssm:SendCommand"
        Resource = [
          "arn:${local.partition}:ssm:${local.region}::document/AWS-RunShellScript",
          "arn:${local.partition}:ssm:${local.region}::document/AWS-RunPowerShellScript",
        ]
      },
      # Its own sessions: AWS tags each with its starter's id.
      {
        Effect    = "Allow", Action = "ssm:TerminateSession"
        Resource  = "arn:${local.partition}:ssm:${local.region}:${local.account}:session/*"
        Condition = { StringLike = { "ssm:resourceTag/aws:ssmmessages:session-id" = "$${aws:userid}*" } }
      },
      { Effect = "Allow", Action = ["ssm:DescribeInstanceInformation", "ssm:GetCommandInvocation", "ssm:DescribeSessions"], Resource = "*" },
      # Every API sandbox's logs, whatever its role (sandbox.LogPrefix).
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/api/*" },
      {
        Effect    = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn
        Condition = { StringLike = { "s3:prefix" = "logs/api/*" } }
      },
      # Exec payloads (sandbox.ExecKey), which runs-on-sandboxd reads and
      # deletes: never Run Command's parameters, which accounts with read
      # access to SSM see.
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/sb/*/exec/*" },
      # The operator role's name, which alone defines images.
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = local.cli_parameter_arn },
    ]
  })
}

resource "aws_cloudwatch_log_group" "sandbox_api" {
  count             = local.sandbox ? 1 : 0
  name              = "/runs-on/${local.name}/sandbox-api"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "sandbox_api" {
  count            = local.sandbox ? 1 : 0
  function_name    = "${local.name}-sandbox-api"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 30
  role             = aws_iam_role.sandbox_api[0].arn
  filename         = local.lambda_zip["sandbox-api"]
  source_code_hash = filebase64sha256(local.lambda_zip["sandbox-api"])
  environment {
    variables = {
      TABLE                       = aws_dynamodb_table.state.name, QUEUE_URL = aws_sqs_queue.sandbox_requests[0].id,
      STACK                       = local.name, BUCKET = aws_s3_bucket.substrate.id,
      ROLE_ID                     = aws_iam_role.instance.unique_id, ISOLATED_ROLE_ID = aws_iam_role.isolated[0].unique_id,
      MICROVM_ROLE_ID             = local.microvm ? aws_iam_role.microvm[0].unique_id : "", ISOLATED_MICROVM_ROLE_ID = local.sandbox_microvm ? aws_iam_role.isolated_microvm[0].unique_id : "",
      HOST_GUEST_ROLE_ID          = var.byoc ? aws_iam_role.host_guest[0].unique_id : "",
      ISOLATED_HOST_GUEST_ROLE_ID = local.sandbox_byoc ? aws_iam_role.isolated_host_guest[0].unique_id : "",
      USER_ROLE_ARN               = aws_iam_role.user.arn,
      AGENT_ROLE_ID               = local.agents ? aws_iam_role.agent[0].unique_id : "",
      AGENT_HOST_GUEST_ROLE_ID    = local.agents_byoc ? aws_iam_role.agent_host_guest[0].unique_id : "",
      HOST_ROLE_ID                = var.byoc ? aws_iam_role.host[0].unique_id : "",
      MICROVM_BUILD_ROLE_ID       = local.microvm ? aws_iam_role.microvm_build[0].unique_id : "",
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.sandbox_api[0].name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.sandbox_api]
}

resource "aws_lambda_function_url" "sandbox_api" {
  count              = local.sandbox ? 1 : 0
  function_name      = aws_lambda_function.sandbox_api[0].function_name
  authorization_type = "AWS_IAM"
}

# The broker gives each person a stable session name. The same sandbox
# policy scopes transfers to aws:userid for those sessions and other callers.
resource "aws_iam_role_policy_attachment" "user_sandbox_api" {
  count      = local.sandbox ? 1 : 0
  role       = aws_iam_role.user.name
  policy_arn = aws_iam_policy.sandbox_api_user[0].arn
}

resource "aws_iam_policy" "sandbox_api_user" {
  count       = local.sandbox ? 1 : 0
  name_prefix = "${substr(local.name, 0, 30)}-sandbox-api-user-"
  path        = local.iam_path
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = "lambda:InvokeFunctionUrl", Resource = aws_lambda_function.sandbox_api[0].arn
        Condition = { StringEquals = { "lambda:FunctionUrlAuthType" = "AWS_IAM" } }
      },
      {
        Effect    = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.sandbox_api[0].arn
        Condition = { Bool = { "lambda:InvokedViaFunctionUrl" = "true" } }
      },
      # roc: the stack's CLI settings. No logs: an API sandbox's output is
      # its owner's, read through the API, like exec, ssh, cp and forward;
      # files in transit under the caller's own transfer/<user id>/.
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = local.cli_parameter_arn },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject"], Resource = "${aws_s3_bucket.substrate.arn}/transfer/$${aws:userid}/*" },
    ]
  })
  tags = local.tags
}

# The resolver: roc's read of the stack table (sandboxes, API requests,
# webhook jobs), which roc never reads itself.
resource "aws_iam_role" "resolver" {
  name_prefix          = "${substr(local.name, 0, 19)}-resolver-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "resolver" {
  role       = aws_iam_role.resolver.name
  policy_arn = local.lambda_basic
}

resource "aws_iam_role_policy" "resolver" {
  name = "resolver"
  role = aws_iam_role.resolver.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = "dynamodb:GetItem", Resource = aws_dynamodb_table.state.arn
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["SB#*", "R#*", "J#*", "CS#*", "CTL#waiting", "CTL#fleets"] } }
      },
      {
        Effect    = "Allow", Action = "dynamodb:Query", Resource = "${aws_dynamodb_table.state.arn}/index/live"
        Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["?", "1?"] } } # the sandbox shards 0..15
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "resolver" {
  name              = "/runs-on/${local.name}/resolver"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "resolver" {
  function_name    = "${local.name}-resolver"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 128
  timeout          = 15
  role             = aws_iam_role.resolver.arn
  filename         = local.lambda_zip["resolver"]
  source_code_hash = filebase64sha256(local.lambda_zip["resolver"])
  environment {
    variables = {
      TABLE = aws_dynamodb_table.state.name, STACK = local.name, BUCKET = aws_s3_bucket.substrate.id,
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.resolver.name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy_attachment.resolver]
}

# Lambda reports the alias in the invocation ARN. The reader policy grants
# access to this alias only, so the payload cannot widen the scope.
resource "aws_lambda_alias" "product_logs" {
  for_each         = local.product_logs
  name             = "logs-${each.key}"
  function_name    = aws_lambda_function.resolver.function_name
  function_version = "$LATEST"
}

# The stack's page was make_app's alone.
moved {
  from = aws_iam_role.setup[0]
  to   = aws_iam_role.setup
}
moved {
  from = aws_iam_role_policy_attachment.setup[0]
  to   = aws_iam_role_policy_attachment.setup
}
moved {
  from = aws_iam_role_policy.setup[0]
  to   = aws_iam_role_policy.setup
}
moved {
  from = aws_cloudwatch_log_group.setup[0]
  to   = aws_cloudwatch_log_group.setup
}
moved {
  from = aws_lambda_function.setup[0]
  to   = aws_lambda_function.setup
}

# --- Teardown (cmd/runs-ond/teardown.go). Terraform knows nothing of what
# the controller makes while it runs: instances, stopped standbys, MicroVM
# images, sticky disks' volumes. On destroy this function runs the
# controller's task once more, with -teardown, then empties the stack's
# buckets. The controller's service depends on the invocation, so a destroy
# stops the controller first; the invocation depends on what the task
# needs, which goes after. A destroyed module leaves nothing: the cache
# bucket, the sticky disks' snapshots and the pools' scale sets on GitHub
# go too.

resource "aws_iam_role" "teardown" {
  name_prefix          = "${substr(local.name, 0, 19)}-teardown-function-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["lambda"]
  tags                 = local.tags
}

resource "aws_iam_role_policy" "teardown" {
  name = "teardown"
  role = aws_iam_role.teardown.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = "ecs:RunTask"
        Resource  = "arn:${local.partition}:ecs:${local.region}:${local.account}:task-definition/${local.name}-controller:*"
        Condition = { ArnEquals = { "ecs:cluster" = aws_ecs_cluster.this.arn } }
      },
      {
        Effect   = "Allow", Action = "ecs:DescribeTasks"
        Resource = "arn:${local.partition}:ecs:${local.region}:${local.account}:task/${local.name}/*"
      },
      {
        Effect    = "Allow", Action = "ecs:ListTasks", Resource = "*"
        Condition = { ArnEquals = { "ecs:cluster" = aws_ecs_cluster.this.arn } }
      },
      {
        Effect    = "Allow", Action = "iam:PassRole"
        Resource  = [aws_iam_role.kernel.arn, aws_iam_role.controller_execution.arn]
        Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } }
      },
      # Its own log group and no right to make one: the function's last
      # lines arrive after a destroy deleted the group, and would make it
      # again.
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/teardown:*" },
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:ListBucketVersions"], Resource = [aws_s3_bucket.substrate.arn, aws_s3_bucket.cache.arn] },
      { Effect = "Allow", Action = ["s3:DeleteObject", "s3:DeleteObjectVersion"], Resource = ["${aws_s3_bucket.substrate.arn}/*", "${aws_s3_bucket.cache.arn}/*"] },
    ]
  })
}

# Apart from the shared teardown policy (CloudFormation checks the stack's
# status instead, via TeardownStackStatusPolicy).
resource "aws_iam_role_policy" "teardown_service_status" {
  name = "service-status"
  role = aws_iam_role.teardown.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ecs:DescribeServices"
      Resource = "arn:${local.partition}:ecs:${local.region}:${local.account}:service/${local.name}/controller"
    }]
  })
}

resource "aws_cloudwatch_log_group" "teardown" {
  name              = "/runs-on/${local.name}/teardown"
  retention_in_days = 14
  tags              = local.tags
}

resource "aws_lambda_function" "teardown" {
  function_name    = "${local.name}-teardown"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "index.handler"
  memory_size      = 256
  timeout          = 900
  role             = aws_iam_role.teardown.arn
  filename         = local.lambda_zip["teardown"]
  source_code_hash = filebase64sha256(local.lambda_zip["teardown"])
  environment {
    variables = {
      MODE         = "tf"
      STACK        = local.name
      CLUSTER      = aws_ecs_cluster.this.name
      BUCKET       = aws_s3_bucket.substrate.id
      CACHE_BUCKET = aws_s3_bucket.cache.id
    }
  }
  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.teardown.name
  }
  tags       = local.tags
  depends_on = [aws_iam_role_policy.teardown, aws_iam_role_policy.teardown_service_status]
}

# Invoked on every change (the function answers at once) and on destroy,
# when it tears the stack down. It refuses while the controller ECS service is
# still active (even at desired_count = 0 in maintenance mode) and the teardown
# task also requires the stack's lease, so a replaced invocation ends nothing.
resource "aws_lambda_invocation" "teardown" {
  function_name   = aws_lambda_function.teardown.function_name
  lifecycle_scope = "CRUD"
  input = jsonencode({
    Stack          = local.name
    Cluster        = aws_ecs_cluster.this.name
    TaskDefinition = aws_ecs_task_definition.controller.arn
    Bucket         = aws_s3_bucket.substrate.id
    CacheBucket    = aws_s3_bucket.cache.id
    # The service's network.
    AssignPublicIp = length(local.controller_subnet_ids) == 0 ? "ENABLED" : "DISABLED"
    Subnets        = length(local.controller_subnet_ids) == 0 ? local.public_subnet_ids : local.controller_subnet_ids
    SecurityGroups = concat([aws_security_group.controller.id], var.network.controller_security_group_ids)
  })
  # What the task needs besides what its definition names: destroyed after
  # it ran. Its network is the routes and each subnet's use of them: a
  # subnet that lost its route table reaches nothing, and the task cannot
  # pull its image.
  depends_on = [
    aws_route.public, aws_route_table_association.public, aws_route.private, aws_route_table_association.private,
    aws_route.firewall, aws_route_table_association.firewall, aws_route.edge, aws_route_table_association.edge,
    aws_iam_role_policy.kernel, aws_iam_role_policy_attachment.kernel, aws_iam_role_policy.kernel_host_guests,
    aws_iam_role_policy_attachment.kernel_microvm,
    aws_iam_role_policy_attachment.controller_execution, aws_iam_role_policy.controller_execution_otel,
    # The task deletes the runners' own roles, which hold the base policies.
    aws_iam_role_policy_attachment.kernel_runner_roles, aws_iam_policy.runner_base, aws_iam_policy.isolated_base,
    aws_iam_policy.agent_base, aws_iam_policy.microvm_base, aws_iam_policy.isolated_microvm_base,
    aws_iam_policy.host_guest_base, aws_iam_policy.isolated_host_guest_base, aws_iam_policy.agent_host_guest_base,
    # The file system's policy: no sandbox the task ends mounts it without IAM.
    aws_efs_file_system_policy.this,
  ]
}
