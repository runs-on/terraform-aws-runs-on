# pk: SB#<id>, CTL#lease, J#<job>, R#<request>. The live GSI holds only rows
# with a shard attribute (live sandboxes, open jobs and requests).
resource "aws_dynamodb_table" "state" {
  name         = "${local.name}-state"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }
  attribute {
    name = "shard"
    type = "S"
  }
  global_secondary_index {
    name            = "live"
    hash_key        = "shard"
    range_key       = "pk"
    projection_type = "ALL"
  }
  ttl {
    attribute_name = "ttl"
    enabled        = true
  }
  point_in_time_recovery {
    enabled = true
  }
  tags = merge(local.tags, { "runs-on-env" = var.env })
}

locals {
  # The controller's API roles are sbx, sbxmv and sbxhg.
  own_api_roles_arn = "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.sbx*"
  api_base_role_arns = concat(
    aws_iam_role.isolated[*].arn, aws_iam_role.isolated_microvm[*].arn, aws_iam_role.isolated_host_guest[*].arn,
  )
  # Agent sessions use agent (EC2) and aghg (host guest).
  own_agent_roles_arn  = "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.ag*"
  agent_base_role_arns = concat(aws_iam_role.agent[*].arn, aws_iam_role.agent_host_guest[*].arn)
  runner_base_role_arns = concat(
    [aws_iam_role.instance.arn], aws_iam_role.microvm[*].arn, aws_iam_role.host_guest[*].arn,
  )
  sandbox_role_arns = concat(local.api_base_role_arns, local.agent_base_role_arns, local.runner_base_role_arns, [local.own_roles_arn])
  # Every non-controller runtime role: the state table, queues, cache bucket
  # isolation, agent writes, and operator roles hold against them.
  runtime_role_arns = concat(
    local.sandbox_role_arns,
    aws_iam_role.microvm_build[*].arn,
    aws_iam_role.host[*].arn,
  )
  # Isolated BYOC host guest roles trust the controller role, so StateTable's
  # inline ResourcePolicy in CloudFormation matches them by path prefix to
  # avoid a StateTable <-> isolated guest role <-> ControllerRole cycle.
  isolated_host_guest_roles_arn = "arn:${local.partition}:iam::${local.account}:role${local.iam_path}isolated-hosts/*"
  state_table_denied_role_arns = concat(
    [aws_iam_role.instance.arn], aws_iam_role.isolated[*].arn, aws_iam_role.agent[*].arn,
    aws_iam_role.microvm[*].arn, aws_iam_role.isolated_microvm[*].arn,
    aws_iam_role.host_guest[*].arn,
    local.isolated_byoc ? [local.isolated_host_guest_roles_arn] : [],
    [local.own_roles_arn],
    aws_iam_role.microvm_build[*].arn,
    aws_iam_role.host[*].arn,
  )
  state_table_arn = "arn:${local.partition}:dynamodb:${local.region}:${local.account}:table/${local.name}-state"
  vault_table_arn = "arn:${local.partition}:dynamodb:${local.region}:${local.account}:table/${local.name}-vault"
  # Matches any RunsOn role belonging to another stack in the same account.
  # StringLike "*" tests that the tag is there: SQS queue policies refuse a
  # Null condition on this key.
  other_stack_condition = {
    StringLike      = { "aws:PrincipalTag/runs-on-stack-name" = "*" }
    StringNotEquals = { "aws:PrincipalTag/runs-on-stack-name" = local.name }
  }
}

# The controller's whole state: whatever assignable_policy_arns grant jobs,
# the sandboxes' roles never read or write it.
resource "aws_dynamodb_resource_policy" "state" {
  resource_arn = aws_dynamodb_table.state.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "NotFromSandboxes"
        Effect    = "Deny"
        Principal = "*"
        Action    = "dynamodb:*"
        Resource  = [local.state_table_arn, "${local.state_table_arn}/index/*"]
        Condition = { ArnLike = { "aws:PrincipalArn" = local.state_table_denied_role_arns } }
      },
      {
        Sid       = "NotFromOtherStacks"
        Effect    = "Deny"
        Principal = "*"
        Action    = "dynamodb:*"
        Resource  = [local.state_table_arn, "${local.state_table_arn}/index/*"]
        Condition = local.other_stack_condition
      },
    ]
  })
}

# Per-user vault: each person reads and writes only their own user#<user key>
# partition through UserRole (IAM ABAC on runs-on-user).
# Item layout:
#   - secret: pk = "user#<user key>", sk = "item#<name>", value (binary),
#     updated_at (RFC 3339), updated_by (sandbox instance id)
#   - lock:   pk = "user#<user key>", sk = "lock#<name>", holder,
#     expires_at (epoch seconds), ttl
#   - pin:    pk = "pin#<instance or guest id>", sk = "pin", user, ttl
# user# is the only scope for now; a later repo# scope is why the prefix exists.
resource "aws_dynamodb_table" "vault" {
  name         = "${local.name}-vault"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  attribute {
    name = "pk"
    type = "S"
  }
  attribute {
    name = "sk"
    type = "S"
  }
  ttl {
    attribute_name = "ttl"
    enabled        = true
  }
  point_in_time_recovery {
    enabled = true
  }
  tags = merge(local.tags, { "runs-on-env" = var.env })
}

# Whatever assignable_policy_arns grant jobs, sandbox roles never touch the
# vault directly.
resource "aws_dynamodb_resource_policy" "vault" {
  resource_arn = aws_dynamodb_table.vault.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "NotFromSandboxes"
        Effect    = "Deny"
        Principal = "*"
        Action    = "dynamodb:*"
        Resource  = [local.vault_table_arn, "${local.vault_table_arn}/index/*"]
        Condition = { ArnLike = { "aws:PrincipalArn" = local.state_table_denied_role_arns } }
      },
      {
        Sid       = "NotFromOtherStacks"
        Effect    = "Deny"
        Principal = "*"
        Action    = "dynamodb:*"
        Resource  = [local.vault_table_arn, "${local.vault_table_arn}/index/*"]
        Condition = local.other_stack_condition
      },
    ]
  })
}

# The substrate bucket: bin/ (the agents, put by the controller), sb/ (an
# instance's assignment, under its role id and instance id). Its name is
# generated, so that one stack name may be used in several regions of an
# account (a bucket_prefix holds at most 37 characters).
resource "aws_s3_bucket" "substrate" {
  bucket_prefix = "${substr(local.name, 0, 26)}-substrate-"
  force_destroy = true # nothing to keep: the teardown empties it (lambdas.tf)
  tags          = local.tags
}

# Hosts' certificate requests (hosts/<id>/csr.pem) and operator orders
# (hosts/<id>/control.json) reach the kernel through EventBridge.
resource "aws_s3_bucket_notification" "substrate" {
  count       = var.byoc ? 1 : 0
  bucket      = aws_s3_bucket.substrate.id
  eventbridge = true
}

# Magic Cache (extras=s3-cache). It goes with the module: the teardown
# empties it (lambdas.tf), and the provider what a long emptying left.
resource "aws_s3_bucket" "cache" {
  bucket_prefix = "${substr(local.name, 0, 30)}-cache-"
  force_destroy = true
  tags          = local.tags
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = { substrate = aws_s3_bucket.substrate.id, cache = aws_s3_bucket.cache.id }
  bucket   = each.value
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each                = { substrate = aws_s3_bucket.substrate.id, cache = aws_s3_bucket.cache.id }
  bucket                  = each.value
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  for_each = { substrate = aws_s3_bucket.substrate.id, cache = aws_s3_bucket.cache.id }
  bucket   = each.value
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "substrate" {
  bucket = aws_s3_bucket.substrate.id
  # The agent deletes its document when it reads it; this only clears
  # documents of instances that died first.
  rule {
    id     = "expire-assignments"
    status = "Enabled"
    filter {
      prefix = "sb/"
    }
    expiration {
      days = 2
    }
  }
  # Sandbox logs (sandbox.LogPrefix), which roc reads.
  rule {
    id     = "expire-logs"
    status = "Enabled"
    filter {
      prefix = "logs/"
    }
    expiration {
      days = 7
    }
  }
  # roc sandbox cp's files in transit (presigned URLs).
  rule {
    id     = "expire-transfer"
    status = "Enabled"
    filter {
      prefix = "transfer/"
    }
    expiration {
      days = 1
    }
  }
  # MicroVM image build contexts composed by runs-ond (microvm.Builder).
  rule {
    id     = "expire-microvm-images"
    status = "Enabled"
    filter {
      prefix = "microvm/images/"
    }
    expiration {
      days = 30
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "cache" {
  bucket = aws_s3_bucket.cache.id
  rule {
    id     = "expire-cache"
    status = "Enabled"
    filter {
      prefix = "cache/"
    }
    expiration {
      days = var.runners.cache_expiration_in_days
    }
  }
  # Cache isolation's entries, outside cache/ so that the instance role's
  # grants there never reach them.
  rule {
    id     = "expire-scoped-cache"
    status = "Enabled"
    filter {
      prefix = "scoped-cache/"
    }
    expiration {
      days = var.runners.cache_expiration_in_days
    }
  }
  # GHES repository bindings for the cache credential broker (pkg/cachebinding).
  rule {
    id     = "expire-cache-bindings"
    status = "Enabled"
    filter {
      prefix = "runners/cache-bindings/"
    }
    expiration {
      days = 1
    }
  }
  rule {
    id     = "abort-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

locals {
  substrate_arn = aws_s3_bucket.substrate.arn
  cache_arn     = aws_s3_bucket.cache.arn
  # Each bucket's own statements, after TLSOnly.
  bucket_statements = {
    # Whatever the config's policies grant jobs, the sandboxes' roles reach the
    # agents, their own assignment and their own logs, and nothing else
    # here: not the agents' writes (every sandbox runs them), other
    # instances' assignments or the MicroVM images' sources.
    substrate = concat([
      {
        Sid       = "SandboxesOwnKeysOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        NotResource = [
          "${local.substrate_arn}/bin/*",
          "${local.substrate_arn}/sb/$${aws:userid}/*",
          "${local.substrate_arn}/logs/github/$${aws:userid}/*",
        ]
        Condition = {
          ArnLike    = { "aws:PrincipalArn" = concat(local.runner_base_role_arns, [local.own_roles_arn]) }
          ArnNotLike = { "aws:PrincipalArn" = [local.own_api_roles_arn, local.own_agent_roles_arn] }
        }
      },
      {
        Sid       = "AgentsOwnKeysOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        NotResource = [
          "${local.substrate_arn}/bin/*",
          "${local.substrate_arn}/sb/$${aws:userid}/*",
          "${local.substrate_arn}/logs/claude-code/$${aws:userid}/*",
        ]
        Condition = {
          ArnLike = { "aws:PrincipalArn" = concat(local.agent_base_role_arns, [local.own_agent_roles_arn]) }
        }
      },
      {
        Sid       = "ApiSandboxesOwnKeysOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        NotResource = [
          "${local.substrate_arn}/bin/*",
          "${local.substrate_arn}/sb/$${aws:userid}/*",
          "${local.substrate_arn}/logs/api/$${aws:userid}/*",
        ]
        Condition = { ArnLike = { "aws:PrincipalArn" = concat(local.api_base_role_arns, [local.own_api_roles_arn]) } }
      },
      {
        Sid       = "SandboxesReadAgentsOnly"
        Effect    = "Deny"
        Principal = "*"
        NotAction = "s3:GetObject"
        Resource  = "${local.substrate_arn}/bin/*"
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      # Every sandbox runs the sandboxd of bin/, and an enrolled host runs
      # its runs-on-hostd as root and follows it by itself (docs/v4/BYOC.md):
      # whatever else the account grants a role, only the controller puts them.
      {
        Sid       = "AgentsFromTheControllerOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject", "s3:PutObjectAcl", "s3:AbortMultipartUpload"]
        Resource  = "${local.substrate_arn}/bin/*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Sid       = "AgentsDeleteFromControllerOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource  = "${local.substrate_arn}/bin/*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = [aws_iam_role.kernel.arn, aws_iam_role.teardown.arn] } }
      },
      # Only the controller writes host settings, host telemetry config and the
      # hosts CA certificate; only the controller and teardown delete them.
      {
        Sid       = "HostFilesFromTheControllerOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject", "s3:PutObjectAcl", "s3:AbortMultipartUpload"]
        Resource = [
          "${local.substrate_arn}/hosts/*/host.json",
          "${local.substrate_arn}/hosts/telemetry.json",
          "${local.substrate_arn}/hosts/ca.pem",
        ]
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Sid       = "HostFilesDeleteFromControllerOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource = [
          "${local.substrate_arn}/hosts/*/host.json",
          "${local.substrate_arn}/hosts/telemetry.json",
          "${local.substrate_arn}/hosts/ca.pem",
        ]
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = [aws_iam_role.kernel.arn, aws_iam_role.teardown.arn] } }
      },
      ],
      # A host reaches the agents, its own objects (its certificate request
      # and host.json) and the stack's collector for hosts (hosts.TelemetryKey),
      # and writes only its own csr.pem, whatever else the account grants.
      # A filtered list, not `var.hosts ? [...] : []`, which tofu refuses
      # for statements of different shapes; one() reads the role without it.
      [for s in [
        {
          Sid       = "HostsOwnPrefixOnly"
          Effect    = "Deny"
          Principal = "*"
          Action    = "s3:*"
          NotResource = [
            "${local.substrate_arn}/bin/*",
            "${local.substrate_arn}/hosts/$${aws:PrincipalTag/x509Subject/CN}/*",
            "${local.substrate_arn}/hosts/telemetry.json",
          ]
          Condition = { ArnEquals = { "aws:PrincipalArn" = one(aws_iam_role.host[*].arn) } }
        },
        {
          Sid         = "HostsWriteCsrOnly"
          Effect      = "Deny"
          Principal   = "*"
          NotAction   = "s3:GetObject"
          NotResource = "${local.substrate_arn}/hosts/$${aws:PrincipalTag/x509Subject/CN}/csr.pem"
          Condition   = { ArnEquals = { "aws:PrincipalArn" = one(aws_iam_role.host[*].arn) } }
        },
      ] : s if var.byoc],
    )
    # Cache isolation, whatever the config's policies grant jobs: non-controller
    # runtime roles reach scoped-cache/ only through the broker's sessions,
    # and only the controller writes the keys and config the broker trusts.
    cache = [
      {
        Sid       = "ScopedCacheThroughTheBroker"
        Effect    = "Deny"
        Principal = "*"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion",
          "s3:GetObjectAttributes",
          "s3:GetObjectTagging",
          "s3:PutObject",
          "s3:PutObjectTagging",
          "s3:DeleteObject",
          "s3:DeleteObjectVersion",
          "s3:AbortMultipartUpload",
          "s3:ListMultipartUploadParts",
          "s3:RestoreObject",
        ]
        Resource  = "${local.cache_arn}/scoped-cache/*"
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns }, StringNotLike = { "aws:userid" = "*:runs-on-cache-i-*" } }
      },
      {
        Sid       = "ScopedCacheListThroughTheBroker"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:ListBucket", "s3:ListBucketVersions"]
        Resource  = local.cache_arn
        Condition = {
          ArnLike       = { "aws:PrincipalArn" = local.runtime_role_arns }
          StringNotLike = { "aws:userid" = "*:runs-on-cache-i-*" }
          StringLike    = { "s3:prefix" = "scoped-cache*" }
        }
      },
      {
        Sid       = "CacheMultipartListThroughTheBroker"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:ListBucketMultipartUploads"
        Resource  = local.cache_arn
        Condition = {
          ArnLike       = { "aws:PrincipalArn" = local.runtime_role_arns }
          StringNotLike = { "aws:userid" = "*:runs-on-cache-i-*" }
        }
      },
      {
        Sid       = "GitHubKeysFromTheController"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject", "s3:PutObjectAcl", "s3:AbortMultipartUpload"]
        Resource = [
          "${local.cache_arn}/agents/github-jwks.json",
          "${local.cache_arn}/agents/broker-config.json",
          "${local.cache_arn}/agents/identity-config.json",
          "${local.cache_arn}/runners/cache-bindings/*",
        ]
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.kernel.arn } }
      },
      {
        Sid       = "GitHubKeysDeleteFromControllerOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource = [
          "${local.cache_arn}/agents/github-jwks.json",
          "${local.cache_arn}/agents/broker-config.json",
          "${local.cache_arn}/agents/identity-config.json",
          "${local.cache_arn}/runners/cache-bindings/*",
        ]
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = [aws_iam_role.kernel.arn, aws_iam_role.teardown.arn] } }
      },
      {
        Sid       = "CacheBindingsNoRuntimeRead"
        Effect    = "Deny"
        Principal = "*"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion",
          "s3:GetObjectAttributes",
          "s3:GetObjectTagging",
          "s3:RestoreObject",
        ]
        Resource  = "${local.cache_arn}/runners/cache-bindings/*"
        Condition = { ArnLike = { "aws:PrincipalArn" = local.runtime_role_arns } }
      },
      {
        Sid       = "CacheBindingsNoRuntimeList"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:ListBucket", "s3:ListBucketVersions"]
        Resource  = local.cache_arn
        Condition = {
          ArnLike    = { "aws:PrincipalArn" = local.runtime_role_arns }
          StringLike = { "s3:prefix" = "runners/cache-bindings*" }
        }
      },
    ]
  }
}

resource "aws_s3_bucket_policy" "this" {
  for_each = { substrate = aws_s3_bucket.substrate, cache = aws_s3_bucket.cache }
  bucket   = each.value.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "TLSOnly"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [each.value.arn, "${each.value.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "NotFromOtherStacks"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [each.value.arn, "${each.value.arn}/*"]
        Condition = local.other_stack_condition
      },
    ], local.bucket_statements[each.key])
  })
  depends_on = [aws_s3_bucket_public_access_block.this]
}

# extras=ecr-cache: a registry for BuildKit's type=registry cache, shared by
# the stack's sandboxes, expired as the cache bucket.
resource "aws_ecr_repository" "cache" {
  name                 = "${local.name}/cache"
  image_tag_mutability = "MUTABLE"
  force_delete         = true
  tags                 = local.tags
}

resource "aws_ecr_lifecycle_policy" "cache" {
  repository = aws_ecr_repository.cache.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "cache expiry"
      selection    = { tagStatus = "any", countType = "sinceImagePushed", countUnit = "days", countNumber = var.runners.cache_expiration_in_days }
      action       = { type = "expire" }
    }]
  })
}

# efs: the file system's policy, set before the controller starts (its
# service depends on it): without one, EFS lets any client that reaches a
# mount target mount the whole file system, anonymously. This one grants
# anonymous clients nothing and refuses plain NFS, so every mount is an IAM
# one over TLS, and each product mounts its own directory alone, through the
# access point its role names (the roles' AccessPointArn conditions).
locals {
  efs_id = var.efs == null ? "" : var.efs.file_system_id
  efs_access_points = {
    github  = var.efs != null
    sandbox = var.efs != null && local.sandbox
    agents  = var.efs != null && local.agents
  }
}

resource "aws_efs_file_system_policy" "this" {
  count          = var.efs != null ? 1 : 0
  file_system_id = local.efs_id
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "runs-on"
    Statement = [{
      Sid       = "IamAndTlsOnly", Effect = "Deny", Principal = { AWS = "*" }, Action = "*"
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# A directory of the file system for each product, which only that
# product's role may mount. EFS makes the directory at its first mount,
# owned by the runner user (uid 1001 in the RunsOn images); root keeps root
# (ClientRootAccess), so a job's sudo works there as on its own disk.
resource "aws_efs_access_point" "github" {
  count          = local.efs_access_points.github ? 1 : 0
  file_system_id = local.efs_id
  root_directory {
    path = "/github"
    creation_info {
      owner_uid   = 1001
      owner_gid   = 1001
      permissions = "0755"
    }
  }
  tags = merge(local.tags, { Name = "${local.name}-github" })
}

resource "aws_efs_access_point" "sandbox" {
  count          = local.efs_access_points.sandbox ? 1 : 0
  file_system_id = local.efs_id
  root_directory {
    path = "/sandbox"
    creation_info {
      owner_uid   = 1001
      owner_gid   = 1001
      permissions = "0755"
    }
  }
  tags = merge(local.tags, { Name = "${local.name}-sandbox" })
}

resource "aws_efs_access_point" "agents" {
  count          = local.efs_access_points.agents ? 1 : 0
  file_system_id = local.efs_id
  root_directory {
    path = "/agents"
    creation_info {
      owner_uid   = 1001
      owner_gid   = 1001
      permissions = "0755"
    }
  }
  tags = merge(local.tags, { Name = "${local.name}-agents" })
}
