# Enrolled hosts (pkg/sandbox/hosts, docs/v4/BYOC.md). The kernel signs each
# host's certificate with this key and makes the CA certificate and the Roles
# Anywhere trust anchor (<stack>-hosts) from it at its start: Terraform
# cannot make a certificate from a KMS key either. A key spec change replaces
# the key and makes a new CA certificate: every host enrolls again.

resource "aws_kms_key" "hosts_ca" {
  count                    = var.byoc ? 1 : 0
  description              = "${local.name} hosts CA"
  customer_master_key_spec = "ECC_NIST_P384"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "KeyAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      # A signature is a host certificate, which the stack's trust anchor
      # trades for any host's session: the kernel's alone, whatever the
      # account's identity policies grant (kms:Sign on *, kms:*).
      {
        Sid       = "KernelSignsOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["kms:Sign", "kms:CreateGrant"]
        Resource  = "*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
    ]
  })
  tags = local.tags
}

resource "aws_kms_alias" "hosts_ca" {
  count         = var.byoc ? 1 : 0
  name          = "alias/${local.name}-hosts-ca"
  target_key_id = aws_kms_key.hosts_ca[0].key_id
}

# The hosts' reports (heartbeats, guest exits), which the kernel accepts from
# <HostRoleId>:<the serial of one of the host's certificates> only, and their
# certificate requests (aws_cloudwatch_event_rule.host_requests).
resource "aws_sqs_queue" "host_events" {
  count                     = var.byoc ? 1 : 0
  name                      = "${local.name}-host-events"
  message_retention_seconds = 3600
  sqs_managed_sse_enabled   = true
  tags                      = local.tags
}

resource "aws_sqs_queue_policy" "host_events" {
  count     = var.byoc ? 1 : 0
  queue_url = aws_sqs_queue.host_events[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.host_events[0].arn
        Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.host_requests[0].arn } }
      },
      # Only enrolled hosts (HostRole) and EventBridge (HostRequestsRule) may
      # enqueue host events, whatever other identity policies grant.
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.host_events[0].arn
        Condition = {
          ArnNotEquals         = { "aws:PrincipalArn" = aws_iam_role.host[0].arn }
          ArnNotEqualsIfExists = { "aws:SourceArn" = aws_cloudwatch_event_rule.host_requests[0].arn }
        }
      },
      # The kernel alone reads/purges it: a reader elsewhere in the account
      # could drop the hosts' heartbeats and certificate requests.
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.kernel_only_sqs_consume
        Resource  = aws_sqs_queue.host_events[0].arn
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.host_events[0].arn
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Effect    = "Deny"
        Principal = "*"
        Action    = local.sandbox_denied_sqs_admin
        Resource  = aws_sqs_queue.host_events[0].arn
        Condition = local.other_stack_condition
      },
    ]
  })
}

resource "aws_cloudwatch_event_rule" "host_requests" {
  count = var.byoc ? 1 : 0
  name  = "${local.name}-host-requests"
  event_pattern = jsonencode({
    source        = ["aws.s3"]
    "detail-type" = ["Object Created"]
    detail = {
      bucket = { name = [aws_s3_bucket.substrate.id] }
      # Certificate requests, and operators' orders (roc stack byoc drain, resume,
      # rm), which hosts cannot write.
      object = { key = [{ wildcard = "hosts/*/csr.pem" }, { wildcard = "hosts/*/control.json" }] }
    }
  })
  tags = local.tags
}

resource "aws_cloudwatch_event_target" "host_requests" {
  count     = var.byoc ? 1 : 0
  rule      = aws_cloudwatch_event_rule.host_requests[0].name
  target_id = "host-requests"
  arn       = aws_sqs_queue.host_events[0].arn
}

# A host's session: Roles Anywhere trades its certificate (issued by this
# stack's CA, subject CN = its host id) for it, named after the certificate's
# serial and tagged x509Subject/CN.
resource "aws_iam_role" "host" {
  count                = var.byoc ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 30)}-host-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "rolesanywhere.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
      Condition = {
        StringEquals = {
          "aws:SourceAccount"              = local.account
          "aws:PrincipalTag/x509Issuer/CN" = "${local.name} hosts CA"
        }
        ArnLike = {
          "aws:SourceArn" = "arn:${local.partition}:rolesanywhere:${local.region}:${local.account}:trust-anchor/*"
        }
      }
    }]
  })
  tags = local.tags
}

resource "aws_iam_role_policy" "host" {
  count = var.byoc ? 1 : 0
  name  = "host"
  role  = aws_iam_role.host[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = [
          "${aws_s3_bucket.substrate.arn}/bin/*",
          "${aws_s3_bucket.substrate.arn}/hosts/$${aws:PrincipalTag/x509Subject/CN}/host.json",
          "${aws_s3_bucket.substrate.arn}/hosts/telemetry.json",
        ]
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject" # renewals
        Resource = "${aws_s3_bucket.substrate.arn}/hosts/$${aws:PrincipalTag/x509Subject/CN}/csr.pem"
      },
      # runs-on-hostd's own log (hosts.LogStream), which roc reads.
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/sandboxes:log-stream:$${aws:PrincipalTag/x509Subject/CN}/hostd"
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"]
        Resource = "arn:${local.partition}:sqs:${local.region}:${local.account}:${local.name}-host-$${aws:PrincipalTag/x509Subject/CN}"
      },
      {
        Effect   = "Allow"
        Action   = "sqs:SendMessage"
        Resource = aws_sqs_queue.host_events[0].arn
      },
      # Its CI guests' default sessions. Roles Anywhere gives the host session a
      # source identity and transitive x509 tags, which chaining carries:
      # setting them is part of the call. HostGuestRole's trust holds the
      # session names to this host's guests; custom-policy and isolated guest
      # roles live outside hosts/ and trust only the controller.
      {
        Effect   = "Allow"
        Action   = ["sts:AssumeRole", "sts:SetSourceIdentity", "sts:TagSession"]
        Resource = "arn:${local.partition}:iam::${local.account}:role${local.iam_path}hosts/*"
      },
      # Macs' guest images (runs-on-hostd push-image), in the account's
      # repositories under <stack>/hosts/.
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
        Resource = "arn:${local.partition}:ecr:${local.region}:${local.account}:repository/${local.name}/hosts/*"
      },
      local.ssm_guard_statement,
    ]
  })
}

# A CI host guest's default session, minted by its host and named after the
# guest (host-<the host's CN>.<suffix>): sandboxd's grants and CI cache extras.
resource "aws_iam_role" "host_guest" {
  count                = var.byoc ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 25)}-host-guest-"
  path                 = "${local.iam_path}hosts/"
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.host[0].arn }
        Action    = "sts:AssumeRole"
        Condition = { StringLike = { "sts:RoleSessionName" = "host-$${aws:PrincipalTag/x509Subject/CN}.*" } }
      },
      # Chaining's source identity and x509 tags, authorized apart: the session
      # name is not in their request context.
      {
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.host[0].arn }
        Action    = ["sts:SetSourceIdentity", "sts:TagSession"]
      },
    ]
  })
  tags = local.tags
}

resource "aws_iam_policy" "host_guest_base" {
  count       = var.byoc ? 1 : 0
  name_prefix = "${substr(local.name, 0, 20)}-host-guest-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/$${aws:userid}/*" },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/sandboxes:log-stream:*"
      },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn },
      {
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:function:${local.cache_broker_name}"
      },
      {
        Effect    = "Allow"
        Action    = ["s3:ListBucket", "s3:ListBucketMultipartUploads"]
        Resource  = aws_s3_bucket.cache.arn
        Condition = { StringLike = { "s3:prefix" = ["cache/pkg/*", "cache/actions/*"] } }
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"]
        Resource = ["${aws_s3_bucket.cache.arn}/cache/pkg/*", "${aws_s3_bucket.cache.arn}/cache/actions/*"]
      },
      { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      {
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage", "ecr:PutImage", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload"]
        Resource = aws_ecr_repository.cache.arn
      },
      { Effect = "Deny", Action = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:AbortMultipartUpload"], Resource = ["${aws_s3_bucket.cache.arn}/cache/git/v1/*", "${aws_s3_bucket.cache.arn}/cache/v1/*"] },
      ],
      local.tag_guard_statements,
      local.deny_stack_lambdas_except_cache_broker,
      length(var.runners.pull_through_prefixes) == 0 ? [] : [{
        Effect    = "Allow"
        Action    = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage", "ecr:CreateRepository", "ecr:BatchImportUpstreamImage"]
        Resource  = [for p in var.runners.pull_through_prefixes : "arn:${local.partition}:ecr:*:*:repository/${p}/*"]
        Condition = { StringEquals = { "aws:ResourceAccount" = local.account, "aws:RequestedRegion" = local.region } }
      }],
    )
  })
}

resource "aws_iam_role_policy_attachment" "host_guest_base" {
  count      = var.byoc ? 1 : 0
  role       = aws_iam_role.host_guest[0].name
  policy_arn = aws_iam_policy.host_guest_base[0].arn
}

# Isolated BYOC host guest roles (sandbox API and Claude Code sessions on BYOC
# hosts): trusted only by the controller (never HostRole directly), which mints
# short-lived guest credentials scoped to each active sandbox.
locals {
  controller_host_guest_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.kernel.arn }
        Action    = "sts:AssumeRole"
        Condition = { StringLike = { "sts:RoleSessionName" = "host-*" } }
      },
      {
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.kernel.arn }
        Action    = "sts:SetSourceIdentity"
      },
    ]
  })
}

resource "aws_iam_role" "isolated_host_guest" {
  count                = local.sandbox_byoc ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 17)}-api-sandbox-hg-"
  path                 = "${local.iam_path}isolated-hosts/"
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.controller_host_guest_trust
  tags                 = local.tags
}

resource "aws_iam_policy" "isolated_host_guest_base" {
  count       = local.sandbox_byoc ? 1 : 0
  name_prefix = "${substr(local.name, 0, 15)}-api-sbx-hg-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/api/$${aws:userid}/*" },
      {
        Effect   = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/sandboxes/api:log-stream:*"
      },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn },
    ], local.isolated_guard_statements, local.deny_all_stack_lambdas)
  })
}

resource "aws_iam_role_policy_attachment" "isolated_host_guest_base" {
  count      = local.sandbox_byoc ? 1 : 0
  role       = aws_iam_role.isolated_host_guest[0].name
  policy_arn = aws_iam_policy.isolated_host_guest_base[0].arn
}

resource "aws_iam_role" "agent_host_guest" {
  count                = local.agents_byoc ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 23)}-agent-hg-"
  path                 = "${local.iam_path}isolated-hosts/"
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.controller_host_guest_trust
  tags                 = local.tags
}

resource "aws_iam_policy" "agent_host_guest_base" {
  count       = local.agents_byoc ? 1 : 0
  name_prefix = "${substr(local.name, 0, 18)}-agent-hg-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/$${aws:userid}/*" },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn },
    ], local.isolated_guard_statements, local.deny_all_stack_lambdas)
  })
}

resource "aws_iam_role_policy_attachment" "agent_host_guest_base" {
  count      = local.agents_byoc ? 1 : 0
  role       = aws_iam_role.agent_host_guest[0].name
  policy_arn = aws_iam_policy.agent_host_guest_base[0].arn
}

# Apart from the controller role, whose ARN the isolated BYOC guest roles' trust
# policies name.
resource "aws_iam_role_policy" "kernel_host_guests" {
  count = local.isolated_byoc ? 1 : 0
  name  = "assume-host-guests"
  role  = aws_iam_role.kernel.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "sts:AssumeRole"
        Resource  = concat(aws_iam_role.isolated_host_guest[*].arn, aws_iam_role.agent_host_guest[*].arn)
        Condition = { StringLike = { "sts:RoleSessionName" = "host-*" } }
      },
      {
        Effect   = "Allow"
        Action   = "sts:SetSourceIdentity"
        Resource = concat(aws_iam_role.isolated_host_guest[*].arn, aws_iam_role.agent_host_guest[*].arn)
      },
    ]
  })
}

resource "aws_rolesanywhere_profile" "hosts" {
  count            = var.byoc ? 1 : 0
  name             = "${local.name}-hosts"
  role_arns        = [aws_iam_role.host[0].arn]
  duration_seconds = 3600
  enabled          = true
  tags             = local.tags
}

resource "aws_cloudwatch_metric_alarm" "hosts_full" {
  count               = var.byoc ? 1 : 0
  alarm_name          = "${local.name}-hosts-full"
  alarm_description   = "Jobs of a BYOC runner (backend: byoc/<group>) have waited over 5 minutes for a slot: every enrolled host of its group that fits them is full, draining, outdated or silent. Add hosts to the group (roc stack byoc ls shows the slots)."
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
  evaluation_interval = 60
  evaluation_criteria {
    promql_criteria {
      query           = "sum(sum_over_time({\"runs_on.sandbox.launches\", ${local.S}, \"runs_on.launch.result\"=\"busy\"}[2m])) > 0"
      pending_period  = 300
      recovery_period = 300
    }
  }
  tags = local.tags
}
