# RunsOn v4: the resources of deploy/v4/stack.yaml, as a module. The two
# install the same thing and are kept in step (docs/v4/ARCHITECTURE.md,
# "AWS resources"); the module adds what composes with your own Terraform:
# an existing network, extra security groups, IAM boundaries and tags.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
# Every availability zone of the region, whatever its state, so that a zone
# reported impaired or unavailable never shifts the subnets' zones; not Local
# or Wavelength Zones, which need an opt-in.
data "aws_availability_zones" "available" {
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
  lifecycle {
    postcondition {
      condition     = var.network.vpc_id != "" || length(self.names) >= coalesce(var.network.availability_zone_count, 2)
      error_message = "This region has ${length(self.names)} availability zones, fewer than network.availability_zone_count: set network.availability_zone_count = ${length(self.names)}, or leave it unset."
    }
  }
}

locals {
  iam_path  = coalesce(var.iam.path, "/runs-on/${local.name}/")
  name      = var.name
  region    = data.aws_region.current.region
  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition
  # Where the controller makes the roles of the runners and fleets whose
  # policies are their own (iam.assignable_policy_arns, cmd/runs-ond/roles.go),
  # and what names them all: <name>.<region>.<kind>.<runner>, as IAM names are
  # the account's and a name may serve in several regions.
  own_roles_path = "${local.iam_path}r/"
  own_roles_arn  = "arn:${local.partition}:iam::${local.account}:role${local.own_roles_path}${local.name}.${local.region}.*"

  github          = contains(var.products, "github")
  sandbox         = contains(var.products, "sandbox")
  claude_code     = contains(var.products, "claude_code")
  agents          = local.claude_code
  microvm         = local.github || local.sandbox
  sandbox_microvm = local.sandbox && local.microvm
  sandbox_byoc    = local.sandbox && var.byoc
  agents_byoc     = local.agents && var.byoc
  # The isolated roles' (the sandbox API's sandboxes, the agents' sessions).
  isolated      = local.sandbox || local.agents
  isolated_byoc = local.isolated && var.byoc

  has_app        = var.github.app_secret_arn != ""
  make_app       = local.github && !local.has_app && var.github.organization != ""
  uses_app       = local.has_app || local.make_app
  github_webhook = local.github && coalesce(var.github.webhook, local.uses_app)
  app_secret_arn = local.has_app ? var.github.app_secret_arn : (
    local.make_app ? aws_secretsmanager_secret.app[0].arn : ""
  )
  # The setup function's public URL: the status page, or the App setup pages
  # while a make_app stack has no App yet.
  setup_url = var.controller.status_page || local.make_app

  # aws-apn-id: AWS Partner Revenue Measurement attributes the tagged
  # resources' usage to RunsOn (internal/prm).
  tags = merge(var.tags, {
    "runs-on-stack-name"      = local.name
    "aws-apn-id-135269210855" = "pc:2b9joblhmcbhnqakspwshptlz"
  })

  # Trust policies: each role is assumed by one AWS service.
  assume = { for svc in ["ec2", "ecs-tasks", "lambda"] : svc => jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "${svc}.amazonaws.com" }, Action = "sts:AssumeRole" }]
  }) }
}

resource "terraform_data" "github_check" {
  lifecycle {
    precondition {
      condition     = !local.github || var.github.organization != "" || var.github.enterprise != "" || var.github.app_secret_arn != ""
      error_message = "When \"github\" is in products, set at least one of github.organization, github.enterprise, or github.app_secret_arn."
    }
  }
}
