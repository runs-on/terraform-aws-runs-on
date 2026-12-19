# The sandboxes' roles and runs-ond's. Every sandbox permission holds only
# from the stack's VPC (aws:ec2InstanceSourceVPC): credentials copied off an
# instance are no use elsewhere.

locals {
  ssm_policy = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedEC2InstanceDefaultPolicy"
  in_vpc     = { "aws:ec2InstanceSourceVPC" = local.vpc_id }
  brokered   = { "aws:PrincipalTag/runs-on-cache-brokered" = "true" }

  # The sandbox protocol: the agent binaries, the instance's own assignment
  # documents and logs (${aws:userid} of an instance role session is
  # <RoleId>:<instance id>) and the events queue.
  protocol_statements = { for product, logs in { instance = "logs/github", isolated = "logs/api", agent = "logs/claude-code" } : product => [
    { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/bin/*", Condition = { StringEquals = local.in_vpc } },
    { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*", Condition = { StringEquals = local.in_vpc } },
    { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/${logs}/$${aws:userid}/*", Condition = { StringEquals = local.in_vpc } },
    { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn, Condition = { StringEquals = local.in_vpc } },
  ] }
  # Whatever a role's own policies grant (the config's policies), it must not alter the stack's
  # runs-on-* EC2 tags (sweep, termination, and API-sandbox SSM rely on
  # them). Cover prefix matches, case-insensitive matches on IAM-evaluated
  # keys, and ec2:DeleteTags with an omitted/empty Tags list (which wipes
  # all tags).
  tag_guard_statements = [
    {
      Effect    = "Deny", Action = ["ec2:CreateTags", "ec2:DeleteTags"], Resource = "*"
      Condition = { "ForAnyValue:StringLike" = { "aws:TagKeys" = ["runs-on-*"] } }
    },
    {
      Effect    = "Deny", Action = ["ec2:CreateTags", "ec2:DeleteTags"], Resource = "*"
      Condition = { "ForAnyValue:StringEqualsIgnoreCase" = { "aws:TagKeys" = ["runs-on-group", "runs-on-idle", "runs-on-isolated", "runs-on-launch-token", "runs-on-role-id", "runs-on-sandbox", "runs-on-stack-name", "runs-on-stickydisk-unmounted-at"] } }
    },
    {
      Effect    = "Deny", Action = "ec2:DeleteTags", Resource = "*"
      Condition = { Null = { "aws:TagKeys" = "true" } }
    },
    local.ssm_guard_statement,
  ]
  # Whatever a role's policies grant, workloads and hosts cannot overwrite,
  # delete or relabel any RunsOn SSM parameter, this stack's
  # (/runs-on/<stack>/cli and /runs-on/<stack>/secrets/*) or another's.
  ssm_guard_statement = {
    Effect = "Deny"
    Action = [
      "ssm:PutParameter",
      "ssm:DeleteParameter",
      "ssm:DeleteParameters",
      "ssm:LabelParameterVersion",
      "ssm:AddTagsToResource",
      "ssm:RemoveTagsFromResource",
    ]
    Resource = "arn:${local.partition}:ssm:*:*:parameter/runs-on/*"
  }
  # Whatever a fleet's assignable policies grant, sandboxes and guests invoke
  # no RunsOn Lambda (the sandbox API, resolver, teardown, etc.), of this
  # stack or another in the account: each carries the runs-on-stack-name tag,
  # which Lambda checks on InvokeFunction and InvokeFunctionUrl. Only the
  # broker a role calls by design is left out, qualified too (Lambda also
  # authorizes an unqualified call as :$LATEST).
  stack_lambda_guard = {
    Effect    = "Deny"
    Action    = ["lambda:InvokeFunction", "lambda:InvokeFunctionUrl"]
    Condition = { Null = { "aws:ResourceTag/runs-on-stack-name" = "false" } }
  }
  stack_lambda_prefix    = "arn:${local.partition}:lambda:${local.region}:${local.account}:function:${local.name}"
  deny_all_stack_lambdas = [merge(local.stack_lambda_guard, { Resource = "*" })]
  deny_stack_lambdas_except_cache_broker = [merge(local.stack_lambda_guard, {
    NotResource = ["${local.stack_lambda_prefix}-cache-broker", "${local.stack_lambda_prefix}-cache-broker:*"]
  })]
  deny_stack_lambdas_except_identity_broker = [merge(local.stack_lambda_guard, {
    NotResource = ["${local.stack_lambda_prefix}-identity", "${local.stack_lambda_prefix}-identity:*"]
  })]
  # The isolated roles' own policies never reach the repositories CI jobs
  # build from and pull: the ECR cache, the pull-through rules'.
  isolated_guard_statements = concat(local.tag_guard_statements,
    [{ Effect = "Deny", Action = "ecr:*", Resource = aws_ecr_repository.cache.arn }],
    length(var.runners.pull_through_prefixes) == 0 ? [] : [{
      Effect = "Deny", Action = "ecr:*", Resource = [for p in var.runners.pull_through_prefixes : "arn:${local.partition}:ecr:*:*:repository/${p}/*"]
    }],
    # Nor the caches CI jobs read and write, whatever a runner's policies
    # (the roles the controller makes) or a custom policy reach.
    [{ Effect = "Deny", Action = "s3:*", Resource = [aws_s3_bucket.cache.arn, "${aws_s3_bucket.cache.arn}/*"] }],
  )
  # The file system, through each product's own access point (storage.tf),
  # and for the isolated ones that alone, whatever their policies grant. EFS
  # enforces no source VPC on a mount.
  efs_arn = "arn:${local.partition}:elasticfilesystem:${local.region}:${local.account}:file-system/${local.efs_id}"
  efs_access_point_arns = {
    github  = one(aws_efs_access_point.github[*].arn)
    sandbox = one(aws_efs_access_point.sandbox[*].arn)
    agents  = one(aws_efs_access_point.agents[*].arn)
  }
  # Each product's EFS statements: the file system through its own access
  # point, and nothing else of it, whatever its policies grant (not its
  # root, another product's access point or its policy).
  # DescribeMountTargets is mount.efs's lookup when DNS finds no target.
  efs_statements = { for p, arn in local.efs_access_point_arns : p => [
    {
      Effect    = "Allow", Action = ["elasticfilesystem:ClientMount", "elasticfilesystem:ClientWrite", "elasticfilesystem:ClientRootAccess"]
      Resource  = local.efs_arn
      Condition = { StringEquals = { "elasticfilesystem:AccessPointArn" = arn } }
    },
    {
      Effect    = "Deny", NotAction = "elasticfilesystem:DescribeMountTargets", Resource = local.efs_arn
      Condition = { StringNotEquals = { "elasticfilesystem:AccessPointArn" = arn } }
    },
    {
      Effect   = "Allow", Action = "elasticfilesystem:DescribeMountTargets"
      Resource = local.efs_arn, Condition = { StringEquals = local.in_vpc }
    },
  ] }
  # sandboxd's log (sandbox.LogGroup), by role: append only, as on v3.
  log_statement = { for role, group in { instance = "sandboxes", isolated = "sandboxes/api" } : role => {
    Effect    = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
    Resource  = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/${group}:log-stream:*"
    Condition = { StringEquals = local.in_vpc }
  } }
}

resource "aws_iam_role" "instance" {
  name_prefix          = "${substr(local.name, 0, 30)}-runner-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  # Cache isolation: the broker mints sessions of this role, tagged with the
  # job's repository, under a session policy limited to its cache scopes.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" },
      { Effect = "Allow", Principal = { AWS = aws_iam_role.cache_broker.arn }, Action = "sts:AssumeRole", Condition = local.cache_broker_assume },
      { Effect = "Allow", Principal = { AWS = aws_iam_role.cache_broker.arn }, Action = "sts:TagSession", Condition = local.cache_broker_tags },
    ]
  })
  tags = local.tags
}

# Session Manager (roc sandbox ssh, exec, cp and forward), without the Parameter
# Store reads of AmazonSSMManagedInstanceCore.
resource "aws_iam_role_policy_attachment" "instance" {
  for_each   = toset([local.ssm_policy])
  role       = aws_iam_role.instance.name
  policy_arn = each.value
}

resource "aws_iam_role_policy_attachment" "instance_base" {
  role       = aws_iam_role.instance.name
  policy_arn = aws_iam_policy.runner_base.arn
}

# The runner role's own permissions, apart from the role: the controller
# gives them to the roles it makes for the runners whose policies are their
# own (assignable_policy_arns), for their CI jobs. The cache broker's sessions
# are the runner role's, whatever the caller's role.
resource "aws_iam_policy" "runner_base" {
  name_prefix = "${substr(local.name, 0, 30)}-runner-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(local.protocol_statements.instance, [local.log_statement.instance], [
      {
        Effect    = "Allow", Action = ["s3:ListBucket", "s3:ListBucketMultipartUploads"], Resource = aws_s3_bucket.cache.arn
        Condition = { StringLike = { "s3:prefix" = ["cache/pkg/*", "cache/actions/*"] }, StringEquals = local.in_vpc }
      },
      {
        Effect   = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"]
        Resource = ["${aws_s3_bucket.cache.arn}/cache/pkg/*", "${aws_s3_bucket.cache.arn}/cache/actions/*"], Condition = { StringEquals = local.in_vpc }
      },
      # The token ECR issues for this lasts 12 hours, wherever it goes: it
      # reaches the cache repository and the pull-through rules'
      # repositories only.
      { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*", Condition = { StringEquals = local.in_vpc } },
      {
        Effect   = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage", "ecr:PutImage", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload"]
        Resource = aws_ecr_repository.cache.arn, Condition = { StringEquals = local.in_vpc }
      }], local.tag_guard_statements,
      # extras=ecr-pull-through: a rule's first pull of an image makes its
      # repository and imports the image.
      length(var.runners.pull_through_prefixes) == 0 ? [] : [{
        Effect    = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage", "ecr:CreateRepository", "ecr:BatchImportUpstreamImage"]
        Resource  = [for p in var.runners.pull_through_prefixes : "arn:${local.partition}:ecr:*:*:repository/${p}/*"]
        Condition = { StringEquals = merge(local.in_vpc, { "aws:ResourceAccount" = local.account, "aws:RequestedRegion" = local.region }) }
      }],
      [for s in local.efs_statements.github : s if local.efs_access_points.github],
      [
        # The shared Magic Cache and git cache entries stay unread, and
        # unwritten: a job could otherwise leave entries that the stack would
        # serve were isolation turned off.
        { Effect = "Deny", Action = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:AbortMultipartUpload"], Resource = ["${aws_s3_bucket.cache.arn}/cache/git/v1/*", "${aws_s3_bucket.cache.arn}/cache/v1/*"] },
        # The fixed name breaks the cycle between the runner role and the
        # function, which names the role.
        {
          Effect    = "Allow", Action = "lambda:InvokeFunction", Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:function:${local.cache_broker_name}"
          Condition = { StringEquals = local.in_vpc }
        },
      ],
      local.deny_stack_lambdas_except_cache_broker,
    )
  })
}

# Cache isolation (v3's): only the broker's sessions (its session name prefix
# and tag) reach scoped-cache/, and its session policy narrows them to the
# job's repository and scopes. They are not instance credentials, so they
# carry no source VPC.
resource "aws_iam_role_policy" "instance_scoped_cache" {
  name = "scoped-cache"
  role = aws_iam_role.instance.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow", Action = ["s3:ListBucket", "s3:ListBucketMultipartUploads"], Resource = aws_s3_bucket.cache.arn
        Condition = { StringLike = { "s3:prefix" = ["scoped-cache/*"], "aws:userid" = "*:runs-on-cache-i-*" }, StringEquals = local.brokered }
      },
      {
        Effect    = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"], Resource = "${aws_s3_bucket.cache.arn}/scoped-cache/*"
        Condition = { StringLike = { "aws:userid" = "*:runs-on-cache-i-*" }, StringEquals = local.brokered }
      },
      # The git cache deletes the claims it gives up.
      {
        Effect    = "Allow", Action = "s3:DeleteObject", Resource = "${aws_s3_bucket.cache.arn}/scoped-cache/*/git/*"
        Condition = { StringLike = { "aws:userid" = "*:runs-on-cache-i-*" }, StringEquals = local.brokered }
      },
    ]
  })
}

resource "aws_iam_instance_profile" "instance" {
  name_prefix = "${substr(local.name, 0, 30)}-runner-"
  path        = local.iam_path
  role        = aws_iam_role.instance.name
  tags        = local.tags
}

# The isolated roles. The sandbox API's sandboxes (isolated) run whatever its
# callers send, and the agents' sessions (agent) whatever the people who may
# start one (claude.ai organization members) ask, both less trusted than the
# repositories of CI jobs: each role reaches the sandbox protocol and nothing
# else, unless a sandbox fleet or Claude Code fleet names policies of its own
# (assignable_policy_arns), and EFS under their own directory. No caches, ECR
# or runner policies. A role each, so neither product gets the other's
# policies, files, or logs.
resource "aws_iam_role" "isolated" {
  count                = local.sandbox ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 25)}-api-sandbox-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["ec2"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "isolated" {
  count      = local.sandbox ? 1 : 0
  role       = aws_iam_role.isolated[0].name
  policy_arn = local.ssm_policy
}

resource "aws_iam_policy" "isolated_base" {
  count       = local.sandbox ? 1 : 0
  name_prefix = "${substr(local.name, 0, 25)}-api-sandbox-base-"
  path        = local.iam_path
  tags        = local.tags
  policy      = jsonencode({ Version = "2012-10-17", Statement = concat(local.protocol_statements.isolated, [local.log_statement.isolated], local.isolated_guard_statements, local.deny_all_stack_lambdas, [for s in local.efs_statements.sandbox : s if local.efs_access_points.sandbox]) })
}

resource "aws_iam_role_policy_attachment" "isolated_base" {
  count      = local.sandbox ? 1 : 0
  role       = aws_iam_role.isolated[0].name
  policy_arn = aws_iam_policy.isolated_base[0].arn
}

resource "aws_iam_instance_profile" "isolated" {
  count       = local.sandbox ? 1 : 0
  name_prefix = "${substr(local.name, 0, 25)}-api-sandbox-"
  path        = local.iam_path
  role        = aws_iam_role.isolated[0].name
  tags        = local.tags
}

# The agents' sessions' (EC2, whose sandboxd writes to S3 alone), and the base
# policy for Claude Code fleets with policies of their own.
resource "aws_iam_role" "agent" {
  count                = local.agents ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 30)}-agent-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["ec2"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "agent" {
  count      = local.agents ? 1 : 0
  role       = aws_iam_role.agent[0].name
  policy_arn = local.ssm_policy
}

resource "aws_iam_policy" "agent_base" {
  count       = local.agents ? 1 : 0
  name_prefix = "${substr(local.name, 0, 30)}-agent-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      local.protocol_statements.agent,
      local.isolated_guard_statements,
      [for s in local.efs_statements.agents : s if local.efs_access_points.agents],
      [{
        Effect    = "Allow", Action = "lambda:InvokeFunction", Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:function:${local.identity_broker_name}"
        Condition = { StringEquals = local.in_vpc }
      }],
      local.deny_stack_lambdas_except_identity_broker,
    )
  })
}

resource "aws_iam_role_policy_attachment" "agent_base" {
  count      = local.agents ? 1 : 0
  role       = aws_iam_role.agent[0].name
  policy_arn = aws_iam_policy.agent_base[0].arn
}

resource "aws_iam_instance_profile" "agent" {
  count       = local.agents ? 1 : 0
  name_prefix = "${substr(local.name, 0, 30)}-agent-"
  path        = local.iam_path
  role        = aws_iam_role.agent[0].name
  tags        = local.tags
}

# A Lambda MicroVM's execution role (family=microvm): the sandbox protocol and
# sandboxd's log, as the instance role, without the VPC that MicroVMs are
# outside of, and nothing else (no caches, ECR or EFS). Its session is
# Lambda-microvmsExecutor-<microvm id> (sandbox.Principal).
locals {
  microvm_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = ["sts:AssumeRole", "sts:TagSession"]
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
}

resource "aws_iam_role" "microvm" {
  count                = local.microvm ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 22)}-runner-microvm-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.microvm_trust
  tags                 = local.tags
}

resource "aws_iam_policy" "microvm_base" {
  count       = local.microvm ? 1 : 0
  name_prefix = "${substr(local.name, 0, 20)}-runner-mvm-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({ Version = "2012-10-17", Statement = concat([
    { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*" },
    { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/github/$${aws:userid}/*" },
    {
      Effect   = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = [for g in ["sandboxes", "sandboxes/microvms"] : "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/${g}:log-stream:*"]
    },
    { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn },
  ], local.tag_guard_statements, local.deny_all_stack_lambdas) })
}

resource "aws_iam_role_policy_attachment" "microvm_base" {
  count      = local.microvm ? 1 : 0
  role       = aws_iam_role.microvm[0].name
  policy_arn = aws_iam_policy.microvm_base[0].arn
}

# API MicroVMs write to logs/api/ and the API log group, including their console.
resource "aws_iam_role" "isolated_microvm" {
  count                = local.sandbox_microvm ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 17)}-api-sandbox-microvm-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.microvm_trust
  tags                 = local.tags
}

resource "aws_iam_policy" "isolated_microvm_base" {
  count       = local.sandbox_microvm ? 1 : 0
  name_prefix = "${substr(local.name, 0, 16)}-api-sbx-mvm-base-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({ Version = "2012-10-17", Statement = concat([
    { Effect = "Allow", Action = ["s3:GetObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/$${aws:userid}/*" },
    { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/logs/api/$${aws:userid}/*" },
    {
      Effect   = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/sandboxes/api:log-stream:*"
    },
    { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.agent_events.arn },
  ], local.isolated_guard_statements, local.deny_all_stack_lambdas) })
}

resource "aws_iam_role_policy_attachment" "isolated_microvm_base" {
  count      = local.sandbox_microvm ? 1 : 0
  role       = aws_iam_role.isolated_microvm[0].name
  policy_arn = aws_iam_policy.isolated_microvm_base[0].arn
}

# Builds the stack's MicroVM images (microvm.Builder in runs-ond) from the
# contexts it composes under the bucket's microvm/images/.
resource "aws_iam_role" "microvm_build" {
  count                = local.microvm ? 1 : 0
  name_prefix          = "${substr(local.name, 0, 17)}-microvm-image-build-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.microvm_trust
  tags                 = local.tags
}

resource "aws_iam_role_policy" "microvm_build" {
  count = local.microvm ? 1 : 0
  name  = "build"
  role  = aws_iam_role.microvm_build[0].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/microvm/images/*" },
    {
      Effect   = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/runs-on/${local.name}/microvm-images:log-stream:*"
    },
  ] })
}

moved {
  from = aws_iam_role.microvm
  to   = aws_iam_role.microvm[0]
}
moved {
  from = aws_iam_role.microvm_build
  to   = aws_iam_role.microvm_build[0]
}
moved {
  from = aws_iam_role_policy.microvm_build
  to   = aws_iam_role_policy.microvm_build[0]
}

# runs-ond: the controller task's role.
resource "aws_iam_role" "kernel" {
  name_prefix          = "${substr(local.name, 0, 26)}-controller-"
  path                 = local.iam_path
  permissions_boundary = var.iam.permissions_boundary
  assume_role_policy   = local.assume["ecs-tasks"]
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "kernel" {
  for_each   = toset(var.iam.controller_policy_arns)
  role       = aws_iam_role.kernel.name
  policy_arn = each.value
}

# The roles the controller makes for the runners and fleets whose policies are
# their own (assignable_policy_arns, cmd/runs-ond/roles.go), across ec2 (ci,
# sbx, agent), lambda (cimv, sbxmv), and byoc/* (cihg, sbxhg, aghg), and
# nothing else: with the policies assignable_policy_arns lists and the
# product's base policies, never an inline policy (PutRolePolicy) or a trust
# edit (UpdateAssumeRolePolicy), and with the module's permissions boundary.
#
# A role's whole lifecycle is on one ARN for all the kinds (own_roles_arn: the
# controller's path holds only these), and only passing and assuming one name
# its kinds: a managed policy holds 6,144 characters, which eight ARNs per
# statement with a long stack name overflow.
resource "aws_iam_policy" "runner_roles" {
  name_prefix = "${substr(local.name, 0, 30)}-runner-roles-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      # Detaching takes away: any policy, so that a role a policy left the
      # list with can still go.
      {
        Effect = "Allow", Action = ["iam:GetRole", "iam:DeleteRole", "iam:ListAttachedRolePolicies", "iam:DetachRolePolicy"], Resource = local.own_roles_arn
        }, {
        Effect = "Allow", Action = ["iam:GetInstanceProfile", "iam:DeleteInstanceProfile", "iam:RemoveRoleFromInstanceProfile"], Resource = local.own_profile_arns
        }, {
        Effect = "Allow", Action = ["iam:ListRoles", "iam:ListInstanceProfiles"], Resource = "*"
      }],
      local.assignable ? [{
        Effect = "Allow", Action = ["iam:CreateRole", "iam:TagRole"], Resource = local.own_roles_arn
      }] : [],
      local.assignable ? [{
        Effect = "Allow", Action = ["iam:CreateInstanceProfile", "iam:TagInstanceProfile", "iam:AddRoleToInstanceProfile"], Resource = local.own_profile_arns
      }] : [],
      local.assignable ? [{
        Effect    = "Allow", Action = "iam:PassRole", Resource = local.own_ec2_role_arns
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      }] : [],
      local.assignable && local.microvm ? [{
        Effect    = "Allow", Action = "iam:PassRole", Resource = local.own_microvm_role_arns
        Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } }
      }] : [],
      local.assignable && var.byoc ? [{
        Effect    = "Allow", Action = "sts:AssumeRole", Resource = local.own_byoc_role_arns
        Condition = { StringLike = { "sts:RoleSessionName" = "host-*" } }
      }] : [],
      local.assignable && var.byoc ? [{
        Effect = "Allow", Action = "sts:SetSourceIdentity", Resource = local.own_byoc_role_arns
      }] : [],
      local.assignable ? [{
        Effect    = "Allow", Action = "iam:AttachRolePolicy", Resource = local.own_roles_arn
        Condition = { ArnEquals = { "iam:PolicyARN" = distinct(concat(var.iam.assignable_policy_arns, local.runner_role_policies, local.sandbox_role_policies, local.agent_role_policies, local.microvm_role_policies, local.isolated_microvm_role_policies, local.host_guest_role_policies, local.isolated_host_guest_role_policies, local.agent_host_guest_role_policies)) } }
      }] : [],
      # Each role gets the module's boundary, as its own roles do.
      var.iam.permissions_boundary == null ? [] : [{
        Effect    = "Deny", Action = ["iam:CreateRole", "iam:PutRolePermissionsBoundary"], Resource = local.own_roles_arn
        Condition = { StringNotEquals = { "iam:PermissionsBoundary" = var.iam.permissions_boundary } }
      }],
    )
  })
}

resource "aws_iam_role_policy_attachment" "kernel_runner_roles" {
  role       = aws_iam_role.kernel.name
  policy_arn = aws_iam_policy.runner_roles.arn
}

# The controller's Lambda MicroVMs (pkg/sandbox/microvm): a policy, not the
# role's, whose inline policies hold 10,240 characters in all. The stack's
# images' only, with internet egress and no ingress.
resource "aws_iam_policy" "kernel_microvm" {
  count       = local.microvm ? 1 : 0
  name_prefix = "${substr(local.name, 0, 30)}-controller-microvm-"
  path        = local.iam_path
  tags        = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "lambda:ListManagedMicrovmImageVersions", Resource = "*" },
      {
        Effect   = "Allow", Action = ["lambda:RunMicrovm", "lambda:SuspendMicrovm", "lambda:ResumeMicrovm"]
        Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:microvm-image:${local.name}-*"
      },
      # The size of an image's snapshot, which each launch reads: the job's
      # cost (microvm.Catalog.SnapshotBytes).
      {
        Effect   = "Allow", Action = ["lambda:ListMicrovmImageBuilds", "lambda:GetMicrovmImageBuild"]
        Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:microvm-image:${local.name}-*"
      },
      # Their builds (microvm.Builder): from the bucket's microvm/ sources,
      # with the build role.
      # Creating an image (and tagging it) names no ARN yet: its tags bind
      # it to the stack; the stack's prefix binds every other action, Run
      # included.
      {
        Effect = "Allow", Action = "lambda:CreateMicrovmImage", Resource = "*"
        Condition = {
          StringEquals                = { "aws:RequestTag/runs-on-stack-name" = local.name }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["runs-on-stack-name", "runs-on-protocol"] }
        }
      },
      {
        Effect = "Allow", Action = "lambda:TagResource", Resource = "*"
        Condition = {
          StringEquals                = { "aws:RequestTag/runs-on-stack-name" = local.name }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["runs-on-stack-name", "runs-on-protocol"] }
        }
      },
      {
        Effect   = "Allow", Action = ["lambda:UpdateMicrovmImage", "lambda:GetMicrovmImageVersion", "lambda:ListMicrovmImageVersions", "lambda:DeleteMicrovmImageVersion", "lambda:TagResource"]
        Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:microvm-image:${local.name}-*"
      },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/microvm/sources/*" },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = "${aws_s3_bucket.substrate.arn}/microvm/images/*" },
      { Effect = "Allow", Action = "iam:PassRole", Resource = aws_iam_role.microvm_build[0].arn, Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } } },
      {
        Effect   = "Allow", Action = "lambda:PassNetworkConnector"
        Resource = [for c in ["INTERNET_EGRESS", "NO_INGRESS"] : "arn:${local.partition}:lambda:${local.region}:aws:network-connector:aws-network-connector:${c}"]
      },
      { Effect = "Allow", Action = "iam:PassRole", Resource = concat(aws_iam_role.microvm[*].arn, aws_iam_role.isolated_microvm[*].arn), Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } } },
      # Lambda's MicroVM call quotas, which pace its calls (microvmRates).
      { Effect = "Allow", Action = "servicequotas:GetServiceQuota", Resource = "arn:${local.partition}:servicequotas:${local.region}:${local.account}:lambda/*" },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "kernel_microvm" {
  count      = local.microvm ? 1 : 0
  role       = aws_iam_role.kernel.name
  policy_arn = aws_iam_policy.kernel_microvm[0].arn
}

locals {
  assignable            = length(var.iam.assignable_policy_arns) > 0
  own_ec2_role_arns     = [for k in ["ci", "sbx", "agent"] : "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.${k}.*"]
  own_microvm_role_arns = [for k in ["cimv", "sbxmv"] : "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.${k}.*"]
  own_byoc_role_arns    = [for k in ["cihg", "sbxhg", "aghg"] : "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.${k}.*"]
  own_profile_arns      = [for k in ["ci", "sbx", "agent"] : "arn:${local.partition}:iam::${local.account}:instance-profile${local.own_roles_path}${local.name}.${local.region}.${k}.*"]
  # What the roles made for runners and fleets hold besides their policies:
  # each product and backend's managed base policies.
  runner_role_policies              = [local.ssm_policy, aws_iam_policy.runner_base.arn]
  sandbox_role_policies             = local.sandbox ? [local.ssm_policy, aws_iam_policy.isolated_base[0].arn] : []
  agent_role_policies               = local.agents ? [local.ssm_policy, aws_iam_policy.agent_base[0].arn] : []
  microvm_role_policies             = local.microvm ? [aws_iam_policy.microvm_base[0].arn] : []
  isolated_microvm_role_policies    = local.sandbox_microvm ? [aws_iam_policy.isolated_microvm_base[0].arn] : []
  host_guest_role_policies          = var.byoc ? [aws_iam_policy.host_guest_base[0].arn] : []
  isolated_host_guest_role_policies = local.sandbox_byoc ? [aws_iam_policy.isolated_host_guest_base[0].arn] : []
  agent_host_guest_role_policies    = local.agents_byoc ? [aws_iam_policy.agent_host_guest_base[0].arn] : []
}

resource "aws_iam_role_policy" "kernel" {
  name = "runs-ond"
  role = aws_iam_role.kernel.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      # Live rows and images can outlast the products that made them.
      { Effect = "Allow", Action = "lambda:ListMicrovmImages", Resource = "*" },
      {
        Effect   = "Allow", Action = ["lambda:TerminateMicrovm", "lambda:GetMicrovmImage", "lambda:DeleteMicrovmImage"]
        Resource = "arn:${local.partition}:lambda:${local.region}:${local.account}:microvm-image:${local.name}-*"
      },
      {
        Effect   = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:BatchWriteItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query"]
        Resource = [aws_dynamodb_table.state.arn, "${aws_dynamodb_table.state.arn}/index/*"]
      },
      {
        Effect   = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"]
        Resource = concat([aws_sqs_queue.agent_events.arn, aws_sqs_queue.ec2_events.arn], aws_sqs_queue.webhooks[*].arn, aws_sqs_queue.sandbox_requests[*].arn)
      },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/sb/*" },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = "${aws_s3_bucket.substrate.arn}/bin/*" }, # PutObject: the agents its image carries
      { Effect = "Allow", Action = "s3:DeleteObject", Resource = "${aws_s3_bucket.substrate.arn}/bin/runner/*" },         # the runner cache's old releases (cmd/runs-ond/runnercache.go)
      # The stack's config (config/stack.yml, which this module or roc
      # stack config apply writes), the last one it was ready with and its
      # verdict (cmd/runs-ond/config.go).
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.substrate.arn}/config/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = ["${aws_s3_bucket.substrate.arn}/config/accepted.yml", "${aws_s3_bucket.substrate.arn}/config/status.json"] },
      # A stack that has no config yet gets its first-boot default
      # (ensureDefaultConfig): created only, if none is there (If-None-Match:
      # *), never overwritten.
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.substrate.arn}/config/stack.yml", Condition = { Null = { "s3:if-none-match" = "false" } } },
      # A restart it asks of itself (a new config, a changed secret) is a
      # deployment of its own service (cmd/runs-ond/handover.go).
      { Effect = "Allow", Action = "ecs:UpdateService", Resource = "arn:${local.partition}:ecs:${local.region}:${local.account}:service/${local.name}/controller" },
      { Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.substrate.arn }, # so a missing agent is a 404, not a 403
      {
        # Cached or batched: never one call per job or disk.
        Effect   = "Allow", Action = ["ec2:CreateFleet", "ec2:DescribeInstances", "ec2:DescribeLaunchTemplateVersions", "ec2:DescribeImages", "ec2:DescribeInstanceTypes", "ec2:DescribeSubnets", "ec2:DescribeVolumes", "ec2:DescribeSnapshots", "ec2:DescribeSpotPriceHistory", "pricing:GetProducts"]
        Resource = "*"
      },
      # Instances are launched only with the stack tag, and tags are written
      # only by launches: the tag condition on these actions then means
      # "launched by this kernel".
      { Effect = "Allow", Action = "ec2:RunInstances", NotResource = "arn:${local.partition}:ec2:*:*:instance/*" },
      {
        Effect    = "Allow", Action = "ec2:RunInstances", Resource = "arn:${local.partition}:ec2:*:*:instance/*"
        Condition = { StringEquals = { "aws:RequestTag/runs-on-stack-name" = local.name } }
      },
      # Sticky volumes (encrypted) and snapshots too, made only from this
      # stack's (the source is a resource of the call).
      {
        Effect    = "Allow", Action = "ec2:CreateVolume", Resource = "arn:${local.partition}:ec2:*:*:volume/*"
        Condition = { StringEquals = { "aws:RequestTag/runs-on-stack-name" = local.name }, Bool = { "ec2:Encrypted" = "true" } }
      },
      {
        Effect    = "Allow", Action = "ec2:CreateSnapshot", Resource = "arn:${local.partition}:ec2:*::snapshot/*"
        Condition = { StringEquals = { "aws:RequestTag/runs-on-stack-name" = local.name } }
      },
      {
        Effect    = "Allow", Action = "ec2:CreateTags", Resource = "*"
        Condition = { StringEquals = { "ec2:CreateAction" = ["CreateFleet", "RunInstances", "CreateVolume", "CreateSnapshot"] } }
      },
      {
        Effect    = "Allow", Action = ["ec2:TerminateInstances", "ec2:StopInstances", "ec2:StartInstances", "ec2:AttachVolume", "ec2:DeleteVolume", "ec2:DeleteSnapshot"], Resource = "*"
        Condition = { StringEquals = { "ec2:ResourceTag/runs-on-stack-name" = local.name } }
      },
      {
        Effect    = "Allow", Action = "ec2:CreateVolume", Resource = "arn:${local.partition}:ec2:*::snapshot/*"
        Condition = { StringEquals = { "ec2:ResourceTag/runs-on-stack-name" = local.name } }
      },
      {
        Effect    = "Allow", Action = "ec2:CreateSnapshot", Resource = "arn:${local.partition}:ec2:*:*:volume/*"
        Condition = { StringEquals = { "ec2:ResourceTag/runs-on-stack-name" = local.name } }
      },
      # private= and nested-virt= launch on versions derived from them.
      { Effect = "Allow", Action = "ec2:CreateLaunchTemplateVersion", Resource = [aws_launch_template.linux.arn, aws_launch_template.windows.arn] },
      { Effect = "Allow", Action = "iam:PassRole", Resource = concat([aws_iam_role.instance.arn], aws_iam_role.isolated[*].arn, aws_iam_role.agent[*].arn) },
      # The account's Spot service-linked role, and with byoc the Roles
      # Anywhere and Auto Scaling ones, made at start when missing
      # (serviceroles.go). Each ARN names its service: no
      # iam:AWSServiceName condition.
      {
        Effect   = "Allow", Action = ["iam:GetRole", "iam:CreateServiceLinkedRole"]
        Resource = concat([local.service_role_arns.spot], var.byoc ? [local.service_role_arns.rolesanywhere, local.service_role_arns.autoscaling] : [])
      }],
      # runs-ond's metrics, to CloudWatch's OTLP endpoint (no resource-level
      # permissions). Sandboxes cannot write metrics.
      local.cloudwatch_metrics ? [{ Effect = "Allow", Action = "cloudwatch:PutMetricData", Resource = "*" }] : [],
      [{
        Effect   = "Allow", Action = ["ssm:GetParameter", "ssm:GetParameters"]
        Resource = "arn:${local.partition}:ssm:${local.region}:${local.account}:parameter/runs-on/${local.name}/secrets/*"
      }],
      # Cache isolation: GitHub's signing keys, optional owner allowlist,
      # and GHES runner repository bindings, for the broker.
      [
        { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = ["${aws_s3_bucket.cache.arn}/agents/github-jwks.json", "${aws_s3_bucket.cache.arn}/runners/cache-bindings/*"] },
        { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = ["${aws_s3_bucket.cache.arn}/agents/broker-config.json", "${aws_s3_bucket.cache.arn}/agents/identity-config.json"] },
      ],
      local.uses_app ? [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = local.app_secret_arn }] : [],
      # otel_headers, read again every 5 minutes: a new value restarts the
      # controller, which ECS gave the old one at start.
      local.otel_headers ? [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.otel_headers[0].arn }] : [],
      # The cost allocation tag, kept active (costs.go), and the costs by it
      # (v3's cost reports): Cost Explorer has no resource-level permissions.
      var.runners.cost_allocation_tag != "" ? [{ Effect = "Allow", Action = ["ce:UpdateCostAllocationTagsStatus", "ce:GetCostAndUsage"], Resource = "*" }] : [],
      local.cost_reports != "no" ? [{ Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.alarms.arn }] : [],
      # enable_waf: the web ACL's IP sets, kept at GitHub's webhook addresses.
      local.waf ? [{ Effect = "Allow", Action = ["wafv2:GetIPSet", "wafv2:UpdateIPSet"], Resource = "arn:${local.partition}:wafv2:${local.region}:${local.account}:regional/ipset/${local.name}-webhooks-*/*" }] : [],
      # Teardown also removes hosts' resources after BYOC is disabled.
      [
        { Effect = "Allow", Action = ["rolesanywhere:ListTrustAnchors", "rolesanywhere:ListCrls", "sqs:ListQueues"], Resource = "*" },
        {
          Effect    = "Allow", Action = ["rolesanywhere:DeleteTrustAnchor", "rolesanywhere:DeleteCrl"], Resource = "*"
          Condition = { StringEquals = { "aws:ResourceTag/runs-on-stack-name" = local.name } }
        },
        {
          Effect   = "Allow", Action = ["sqs:SendMessage", "sqs:DeleteQueue"]
          Resource = "arn:${local.partition}:sqs:${local.region}:${local.account}:${local.name}-host-????????????????"
        },
      ],
      # Hosts: the CA's signatures, its trust anchor, the hosts' objects and
      # command queues, their reports. The CA key by its tag: its policy names
      # this role (KernelSignsOnly), so naming the key here would be a cycle.
      [for s in [
        {
          Effect    = "Allow", Action = ["kms:GetPublicKey", "kms:Sign"]
          Resource  = "arn:${local.partition}:kms:${local.region}:${local.account}:key/*"
          Condition = { StringEquals = { "aws:ResourceTag/runs-on-stack-name" = local.name } }
        },
        # Its own trust anchor and CRL (revoked hosts), made with the stack's
        # tag: never another anchor of the account.
        {
          Effect    = "Allow", Action = ["rolesanywhere:CreateTrustAnchor", "rolesanywhere:ImportCrl", "rolesanywhere:TagResource"], Resource = "*"
          Condition = { StringEquals = { "aws:RequestTag/runs-on-stack-name" = local.name } }
        },
        {
          Effect    = "Allow", Action = ["rolesanywhere:UpdateTrustAnchor", "rolesanywhere:UpdateCrl"], Resource = "*"
          Condition = { StringEquals = { "aws:ResourceTag/runs-on-stack-name" = local.name } }
        },
        { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.substrate.arn}/hosts/*" },
        {
          Effect   = "Allow", Action = ["sqs:CreateQueue", "sqs:TagQueue", "sqs:GetQueueAttributes", "sqs:SetQueueAttributes"]
          Resource = "arn:${local.partition}:sqs:${local.region}:${local.account}:${local.name}-host-*"
        },
        { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"], Resource = one(aws_sqs_queue.host_events[*].arn) },
      ] : s if var.byoc],
    )
  })
}
