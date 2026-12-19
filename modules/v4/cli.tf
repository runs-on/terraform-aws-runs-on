# roc's roles (docs/v4/ARCHITECTURE.md, "roc"), which principals of the
# account assume when their own policies let them: the operator (every
# sandbox, job and the stack), the config operator and the log readers.
# Product readers assume their roles with --role. People who use API
# sandboxes get SandboxApiUserPolicy on their own permission set, IAM user or
# CI role instead of a shared role, so that each keeps its own owner (the
# API's caller()). The parameter holds roc's settings for the stack (no
# secrets).

locals {
  # roc sandbox ssh, exec, cp and forward: Session Manager sessions and Run Command
  # with AWS's documents, files in transit under transfer/. The instances
  # each role may reach are granted next to it.
  ssm_instances = "arn:${local.partition}:ec2:${local.region}:${local.account}:instance/*"
  roc_access_statements = [
    {
      Effect = "Allow", Action = "ssm:StartSession"
      Resource = [
        "arn:${local.partition}:ssm:${local.region}::document/AWS-StartPortForwardingSession",
        "arn:${local.partition}:ssm:${local.region}::document/AWS-StartInteractiveCommand",
        "arn:${local.partition}:ssm:${local.region}:${local.account}:document/SSM-SessionManagerRunShell",
      ]
    },
    {
      Effect = "Allow", Action = "ssm:SendCommand"
      Resource = [
        "arn:${local.partition}:ssm:${local.region}::document/AWS-RunShellScript",
        "arn:${local.partition}:ssm:${local.region}::document/AWS-RunPowerShellScript",
      ]
    },
    # The caller's own sessions: AWS tags each with its starter's id.
    {
      Effect    = "Allow", Action = ["ssm:TerminateSession", "ssm:ResumeSession"]
      Resource  = "arn:${local.partition}:ssm:${local.region}:${local.account}:session/*"
      Condition = { StringLike = { "ssm:resourceTag/aws:ssmmessages:session-id" = "$${aws:userid}*" } }
    },
    { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject"], Resource = "${aws_s3_bucket.substrate.arn}/transfer/*" },
  ]
  cli_parameter_name = "/runs-on/${local.name}/cli"
  cli_parameter_arn  = "arn:${local.partition}:ssm:${local.region}:${local.account}:parameter${local.cli_parameter_name}"
  # Any principal of the account its own policies let, but the stack's own
  # roles, which run jobs and customer policies.
  cli_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow", Principal = { AWS = "arn:${local.partition}:iam::${local.account}:root" },
      Action = ["sts:AssumeRole", "sts:SetSourceIdentity"]
      Condition = {
        ArnNotLike = { "aws:PrincipalArn" = concat(local.runtime_role_arns, [aws_iam_role.kernel.arn]) }
        Null       = { "aws:PrincipalTag/runs-on-stack-name" = "true" }
      }
    }]
  })
}

locals {
  # roc logs, roc stack logs and roc info: the operator's and the logs reader's.
  # The sandboxes of a job, session or request, and where they log (the
  # resolver gives a request's env names, never its values).
  log_read_statements = [
    { Effect = "Allow", Action = "ssm:GetParameter", Resource = local.cli_parameter_arn },
    { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.resolver.arn },
    { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/*" },
    {
      Effect = "Allow", Action = ["logs:FilterLogEvents", "logs:GetLogEvents", "logs:DescribeLogStreams", "logs:StartLiveTail"]
      Resource = [
        "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/*",
        "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/*:log-stream:*",
      ]
    },
    # roc logs --include console
    {
      Effect    = "Allow", Action = "ec2:GetConsoleOutput", Resource = local.ssm_instances
      Condition = { StringEquals = { "aws:ResourceTag/runs-on-stack-name" = local.name } }
    },
  ]
  # roc stack images build: the MicroVM image's source zip, which runs-ond reads.
  # Images are the operators' alone: CI jobs run them.
  image_sources = local.microvm ? [{ Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/microvm/sources/*" }] : []
  # roc stack byoc: an invitation and its token's two URLs (the host's certificate
  # request and host.json), orders, and the status the controller publishes.
  host_operator_grants = var.byoc ? [
    {
      Effect = "Allow", Action = "s3:PutObject"
      Resource = [
        "${aws_s3_bucket.substrate.arn}/hosts/*/enrollment.json",
        "${aws_s3_bucket.substrate.arn}/hosts/*/csr.pem",
        "${aws_s3_bucket.substrate.arn}/hosts/*/control.json",
      ]
    },
    {
      Effect = "Allow", Action = "s3:GetObject"
      Resource = [
        "${aws_s3_bucket.substrate.arn}/hosts/*/host.json",
        "${aws_s3_bucket.substrate.arn}/hosts/status.json",
      ]
    },
  ] : []
}

resource "aws_iam_policy" "operator" {
  name_prefix = "${substr(local.name, 0, 30)}-operator-"
  path        = local.iam_path
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      # roc stack secrets: list metadata (never decrypting or reading secret values)
      # and write/delete the stack's SecureString parameters under /runs-on/<stack>/secrets/.
      { Effect = "Allow", Action = "ssm:DescribeParameters", Resource = "*" },
      {
        Effect   = "Allow",
        Action   = ["ssm:PutParameter", "ssm:DeleteParameter"],
        Resource = "arn:${local.partition}:ssm:${local.region}:${local.account}:parameter/runs-on/${local.name}/secrets/*"
      },
      # roc stack config: the stack's config, and the controller's verdict on it.
      # s3:ListBucket on the prefix makes a stack without one a 404, not a
      # 403.
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/config/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/config/stack.yml" },
      {
        Effect    = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn
        Condition = { StringLike = { "s3:prefix" = ["logs/*", "config/*"] } }
      },
      { Effect = "Allow", Action = "ec2:DescribeInstances", Resource = "*" },
      # Every instance of the stack, and Run Command's own status of a command.
      {
        Effect = "Allow", Action = ["ssm:StartSession", "ssm:SendCommand"], Resource = local.ssm_instances
        Condition = {
          StringEquals = { "ssm:resourceTag/runs-on-stack-name" = local.name }
          BoolIfExists = { "ssm:SessionDocumentAccessCheck" = "true" }
        }
      },
      { Effect = "Allow", Action = ["ssm:DescribeInstanceInformation", "ssm:GetCommandInvocation"], Resource = "*" },
      # roc stack doctor: the controller service and the stack's alarms.
      { Effect = "Allow", Action = "ecs:DescribeServices", Resource = "arn:${local.partition}:ecs:${local.region}:${local.account}:service/${local.name}/controller" },
      # (listing alarms by name prefix needs "*": alarm ARNs are refused)
      { Effect = "Allow", Action = "cloudwatch:DescribeAlarms", Resource = "*" },
      # roc interrupt: FIS experiments run as the interrupt role, which may
      # interrupt only the stack's instances.
      { Effect = "Allow", Action = "fis:ListExperimentTemplates", Resource = "*" },
      {
        Effect = "Allow", Action = ["fis:CreateExperimentTemplate", "fis:StartExperiment", "fis:GetExperiment", "fis:DeleteExperimentTemplate"]
        Resource = [
          "arn:${local.partition}:fis:${local.region}:${local.account}:experiment-template/*",
          "arn:${local.partition}:fis:${local.region}:${local.account}:experiment/*",
          "arn:${local.partition}:fis:${local.region}:${local.account}:action/aws:ec2:send-spot-instance-interruptions",
        ]
      },
      {
        Effect    = "Allow", Action = "iam:PassRole", Resource = aws_iam_role.interrupt.arn
        Condition = { StringEquals = { "iam:PassedToService" = "fis.amazonaws.com" } }
      },
    ], local.log_read_statements, local.roc_access_statements, local.image_sources, local.host_operator_grants)
  })
  tags = local.tags
}

resource "aws_iam_role" "operator" {
  name_prefix          = "${substr(local.name, 0, 28)}-operator-"
  description          = "roc on ${local.name}: every command"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  max_session_duration = 43200
  assume_role_policy   = local.cli_trust
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "operator" {
  for_each   = merge({ operator = aws_iam_policy.operator.arn }, local.sandbox ? { sandbox = aws_iam_policy.sandbox_api_user[0].arn } : {})
  role       = aws_iam_role.operator.name
  policy_arn = each.value
}

# roc stack config and nothing else: for whoever applies the stack's config from CI
# (a role GitHub's OIDC provider trusts, with this policy), where the
# operator's is too much. With the module the config is its `config`
# variable, so this serves reads, and stacks whose config roc owns.
resource "aws_iam_policy" "config_operator" {
  name_prefix = "${substr(local.name, 0, 30)}-config-operator-"
  path        = local.iam_path
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = local.cli_parameter_arn },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/config/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/config/stack.yml" },
      {
        Effect    = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn
        Condition = { StringLike = { "s3:prefix" = ["config/*"] } }
      },
    ]
  })
  tags = local.tags
}

resource "aws_iam_role" "config_operator" {
  name_prefix          = "${substr(local.name, 0, 21)}-config-operator-"
  description          = "roc on ${local.name}: roc stack config only"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.cli_trust
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "config_operator" {
  role       = aws_iam_role.config_operator.name
  policy_arn = aws_iam_policy.config_operator.arn
}

# roc logs, roc stack logs and roc info, and nothing else: for whoever reads
# what jobs, sandboxes, sessions and the stack log (support, on-call), where
# the operator's (a shell on every instance) is too much. Logs hold whatever
# the jobs print.
resource "aws_iam_policy" "logs_reader" {
  name_prefix = "${substr(local.name, 0, 30)}-logs-reader-"
  path        = local.iam_path
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect    = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn
        Condition = { StringLike = { "s3:prefix" = ["logs/*"] } }
      },
    ], local.log_read_statements)
  })
  tags = local.tags
}

resource "aws_iam_role" "logs_reader" {
  name_prefix          = "${substr(local.name, 0, 25)}-logs-reader-"
  description          = "roc on ${local.name}: roc logs only"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  max_session_duration = 43200
  assume_role_policy   = local.cli_trust
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "logs_reader" {
  role       = aws_iam_role.logs_reader.name
  policy_arn = aws_iam_policy.logs_reader.arn
}

# Product readers only get workload logs. Controller, host and console
# logs can contain data from several products.
locals {
  product_logs = { for name, product in {
    "github"      = { enabled = local.github, prefix = "logs/github/" }
    "sandbox"     = { enabled = local.sandbox, prefix = "logs/api/" }
    "claude-code" = { enabled = local.claude_code, prefix = "logs/claude-code/" }
  } : name => product if product.enabled }
}

resource "aws_iam_role" "product_logs" {
  for_each             = local.product_logs
  name_prefix          = "${substr(local.name, 0, 20)}-logs-${each.key}-"
  description          = "roc on ${local.name}: logs for ${each.key} only"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  max_session_duration = 43200
  assume_role_policy   = local.cli_trust
  tags                 = local.tags
}

resource "aws_iam_role_policy" "product_logs" {
  for_each = local.product_logs
  name     = "workload-logs"
  role     = aws_iam_role.product_logs[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = local.cli_parameter_arn },
      { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_alias.product_logs[each.key].arn },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/${each.value.prefix}*" },
      {
        Effect    = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn
        Condition = { StringLike = { "s3:prefix" = "${each.value.prefix}*" } }
      },
    ]
  })
}

# The role FIS assumes for roc interrupt: spot interruptions of the stack's
# instances only.
resource "aws_iam_role" "interrupt" {
  name_prefix          = "${substr(local.name, 0, 19)}-spot-interruption-"
  description          = "roc interrupt on ${local.name}: FIS spot interruptions"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow", Principal = { Service = "fis.amazonaws.com" }, Action = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
  tags = local.tags
}

resource "aws_iam_role_policy" "interrupt" {
  name = "interrupt"
  role = aws_iam_role.interrupt.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = "ec2:SendSpotInstanceInterruptions", Resource = local.ssm_instances
        Condition = { StringEquals = { "aws:ResourceTag/runs-on-stack-name" = local.name } }
      },
      { Effect = "Allow", Action = "ec2:DescribeInstances", Resource = "*" },
    ]
  })
}

resource "aws_ssm_parameter" "cli" {
  name        = local.cli_parameter_name
  type        = "String"
  description = "roc's settings for this RunsOn v4 stack"
  value = jsonencode({
    product         = "v4"
    env             = var.env
    products        = var.products
    region          = local.region
    bucket          = aws_s3_bucket.substrate.id
    resolver        = aws_lambda_function.resolver.function_name
    api             = local.sandbox ? aws_lambda_function_url.sandbox_api[0].function_url : ""
    controller_logs = aws_cloudwatch_log_group.controller.name
    interrupt_role  = aws_iam_role.interrupt.arn
    roles = merge({
      operator = aws_iam_role.operator.arn
      config   = aws_iam_role.config_operator.arn
      logs     = aws_iam_role.logs_reader.arn
    }, { for name, role in aws_iam_role.product_logs : "logs-${name}" => role.arn })
  })
  tags = local.tags
}
