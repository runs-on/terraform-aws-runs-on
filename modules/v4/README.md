# RunsOn v4 Terraform Module

Deploys a RunsOn v4 stack: the same resources and IAM as the CloudFormation template (`deploy/v4/stack.yaml` in the monorepo), as a module that composes with your own Terraform. Use it to put the stack in an existing VPC, add your security groups, endpoints or IAM permissions boundary, and tag everything your way.

- Products: defaults to `["github"]` (add `"sandbox"` or `"claude_code"` when needed).
- GitHub (Organization vs Enterprise):
  - **Organization**: set `github = { organization = "my-org" }` (or pass `github.app_secret_arn` to reuse an existing v3 App — note v3 Apps need `Organization permissions > Self-hosted runners: Read and write` added for org fleets). Without `app_secret_arn`, open `github_app_setup_url` to create and install the App.
  - **Enterprise**: set `github = { enterprise = "my-enterprise" }` (and optionally `url = "https://<tenant>.ghe.com"`). Without `organization` or `app_secret_arn`, no unused GitHub App secret or public webhook URL is created, and fleets in `stack.yml` default to that enterprise (authenticating via SSM `/runs-on/<stack>/secrets/github/enterprise-pat` until GitHub supports Enterprise GitHub Apps for runners).
  - **Hybrid (multi-org App + Enterprise fleets)**: set both `github.organization` and `github.enterprise`.
- Secrets: kept out of Terraform state as SSM `SecureString` parameters under `/runs-on/<stack>/secrets/`. The `secrets` output lists the stack's parameter paths; manage them with `roc stack secrets list|set|unset` (never prints values).
- Network: omit `network.vpc_id` and the module makes a VPC over up to three availability zones (`network.availability_zone_count`: 2 in `us-west-1`, or 2 or 3 to force it): a public subnet in each (and, with `network.private` set, a private subnet in each, behind one NAT gateway). Or pass `network = { vpc_id = ..., public_subnet_ids = ..., private_subnet_ids = ... }`, and run the controller in your NAT subnets with `network.controller_subnet_ids`.
- Status: the `status_page_url` output is the stack's status page (health checks, a first job, troubleshooting links).
- BYOC: `byoc = true` (the template's `BYOC=true`) lets machines you own run the jobs of runners with `backend: byoc/<group>`: bare metal or Macs enrolled with `roc stack byoc add`, or the instances of the examples below.
- macOS runners: [`examples/ec2-mac-hosts`](examples/ec2-mac-hosts) allocates EC2 Mac Dedicated Hosts that enroll with a stack as hosts.
- Linux runners on your own instances: [`examples/ec2-nitro-hosts`](examples/ec2-nitro-hosts) launches EC2 instances that enroll as hosts and run each job in a Nitro Sandbox, with overflow to the stack's EC2 runners. [`examples/ec2-nitro-hosts-autoscaling`](examples/ec2-nitro-hosts-autoscaling) makes them an Auto Scaling group that follows the pool's jobs, on on-demand or spot instances (`spot = true`: an interrupted host's jobs rerun on-demand).
- EFS: `efs` gives the stack a file system that `extras=efs` mounts, each product in a directory of its own. The module sets the file system's policy (IAM and TLS mounts only) before the controller starts, and deletes it on destroy; the file system and its mount targets are yours, as in the example below.
- Config: `config` holds the stack's `github`, `sandbox` and `claude_code` sections, and the runners and images their fleets and jobs may name besides the built-in ones. It is written to `config/stack.yml` in the stack's bucket, and the controller restarts on a valid change within a minute; it keeps running on the previous config when it refuses the new one (`roc stack config check stack.yml` validates first). Terraform owns that file: its next apply puts back a change made elsewhere, and `roc stack config apply` refuses one without `--force`. `config` is an object (`{ content = file("stack.yml") }`), so that its content may name resources made by the same plan, such as a fleet's egress security group. Omit `config` to manage `config/stack.yml` externally with `roc stack config apply` (or GitOps CI using `config_operator_policy_arn`) with zero Terraform drift. Clearing the input deletes the object until the controller restores the last accepted config on its next poll or start. To preserve the exact object when handing it over to `roc`, run `terraform state rm 'module.runs_on.aws_s3_object.config[0]'` before removing `config`, then use `roc stack config apply --force` on the first change.

### Organization setup (`stack.yml` managed by Terraform)

```hcl
module "runs_on" {
  source = "github.com/runs-on/terraform-aws-runs-on//modules/v4?ref=release/v4.0.0-rc.11"

  name             = "runs-on-v4"
  github           = { organization = "my-org" }

  network = {
    vpc_id             = module.vpc.vpc_id
    public_subnet_ids  = module.vpc.public_subnets
    private_subnet_ids = module.vpc.private_subnets
  }
  tags = { team = "ci" }

  # Omit `config` to manage stack.yml externally via `roc stack config apply`.
  config = { content = file("${path.module}/stack.yml") }
}
```

### Enterprise setup (enterprise fleets, `stack.yml` managed by Terraform or `roc`)

```hcl
module "runs_on" {
  source = "github.com/runs-on/terraform-aws-runs-on//modules/v4?ref=release/v4.0.0-rc.11"

  name             = "runs-on-ent"
  github = {
    enterprise = "my-enterprise"
    url        = "https://my-enterprise.ghe.com" # optional; defaults to https://github.com
  }

  config = { content = file("${path.module}/stack.yml") } # or omit to manage via `roc stack config apply`
}
```

### EC2 egress

Set `egress.security_groups` on a fleet or Flex block in `config` to replace
its default group with 1–5 distinct groups from the stack's VPC. The defaults
are `security_group_id` for CI and `isolated_security_group_id` for API
sandboxes and agent sessions. Include the default ID explicitly only if
you want to retain its unrestricted egress. Linux also supports
`egress.proxy` (`http://host:port` or `https://host:port`, without
credentials) and optional `egress.no_proxy` entries. Both settings travel in instance tags. These controls
require EC2 fleets or Flex with no `allow.lambda` entries.

A group made beside the module can be named in the same plan:

```hcl
resource "aws_security_group" "ci" {
  name_prefix = "ci-egress-"
  vpc_id      = module.runs_on.vpc_id
  # your egress rules
}

module "runs_on" {
  # ...
  config = { content = yamlencode({
    github = {
      fleets = {
        ci = {
          runner = "2cpu-linux-x64"
          egress = { security_groups = [aws_security_group.ci.id] }
        }
      }
    }
  }) }
}
```

### With an EFS file system

Allow TCP 2049 on the mount targets from the VPC IPv4 CIDR or from all
groups used for EFS, including any fleet or Flex `egress.security_groups`.
Custom groups must also allow outbound TCP 2049 to the mount targets.

Made beside the module (its id may be unknown when Terraform plans):

```hcl
module "runs_on" {
  # ... as above
  efs = { file_system_id = aws_efs_file_system.runs_on.id }
}

resource "aws_efs_file_system" "runs_on" {
  encrypted       = true
  throughput_mode = "elastic"
  tags            = { Name = "runs-on-v4" }
}

# This example uses only the default groups. Include custom groups here too.
resource "aws_security_group" "efs" {
  name_prefix = "runs-on-v4-efs-"
  description = "RunsOn EFS mount targets: NFS from the sandboxes"
  vpc_id      = module.runs_on.vpc_id
  ingress {
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    security_groups = compact([module.runs_on.security_group_id, module.runs_on.isolated_security_group_id])
  }
}

# One mount target per zone: a private subnet reaches its zone's. The
# module's efs_file_system_id makes them after the file system's policy, so
# nothing mounts it without IAM.
resource "aws_efs_mount_target" "runs_on" {
  count           = length(module.runs_on.public_subnet_ids)
  file_system_id  = module.runs_on.efs_file_system_id
  subnet_id       = module.runs_on.public_subnet_ids[count.index]
  security_groups = [aws_security_group.efs.id]
}
```

```yaml
# stack.yml
runners:
  arm-large:
    family: [m8g, c8g]
    cpu: [8, 16]
    image: ubuntu26-full-arm64
github:
  flex:               # label-shaped jobs (requires GitHub App); omit for fleets only
    allow:
      ec2: ["*"]
      lambda: ["*"]
  fleets:
    default:
      runner: 2cpu-linux-x64
      max_concurrency: 50
      schedule:
        - name: default
          hot: 2
```

<!-- BEGIN_TF_DOCS -->


## Requirements

| Name | Version |
|------|---------|
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.5.7 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | >= 6.45 |

## Providers

| Name | Version |
|------|---------|
| <a name="provider_aws"></a> [aws](#provider\_aws) | >= 6.45 |
| <a name="provider_terraform"></a> [terraform](#provider\_terraform) | n/a |

## Modules

No modules.

## Resources

| Name | Type |
|------|------|
| [aws_api_gateway_deployment.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/api_gateway_deployment) | resource |
| [aws_api_gateway_integration.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/api_gateway_integration) | resource |
| [aws_api_gateway_method.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/api_gateway_method) | resource |
| [aws_api_gateway_rest_api.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/api_gateway_rest_api) | resource |
| [aws_api_gateway_stage.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/api_gateway_stage) | resource |
| [aws_budgets_budget.daily](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/budgets_budget) | resource |
| [aws_cloudwatch_dashboard.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_dashboard) | resource |
| [aws_cloudwatch_event_rule.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_rule) | resource |
| [aws_cloudwatch_event_rule.host_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_rule) | resource |
| [aws_cloudwatch_event_target.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_target) | resource |
| [aws_cloudwatch_event_target.host_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_target) | resource |
| [aws_cloudwatch_log_group.api_sandboxes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.board](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.controller](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.identity_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.microvm_images](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.microvms](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.sandboxes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_metric_alarm.aws](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.promql](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_dynamodb_resource_policy.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_resource_policy) | resource |
| [aws_dynamodb_resource_policy.vault](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_resource_policy) | resource |
| [aws_dynamodb_table.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_table) | resource |
| [aws_dynamodb_table.vault](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_table) | resource |
| [aws_ecr_lifecycle_policy.cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecr_lifecycle_policy) | resource |
| [aws_ecr_repository.cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecr_repository) | resource |
| [aws_ecs_cluster.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecs_cluster) | resource |
| [aws_ecs_service.controller](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecs_service) | resource |
| [aws_ecs_task_definition.controller](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecs_task_definition) | resource |
| [aws_efs_access_point.agents](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/efs_access_point) | resource |
| [aws_efs_access_point.github](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/efs_access_point) | resource |
| [aws_efs_access_point.sandbox](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/efs_access_point) | resource |
| [aws_efs_file_system_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/efs_file_system_policy) | resource |
| [aws_egress_only_internet_gateway.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/egress_only_internet_gateway) | resource |
| [aws_eip.nat](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eip) | resource |
| [aws_iam_instance_profile.agent](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_instance_profile) | resource |
| [aws_iam_instance_profile.instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_instance_profile) | resource |
| [aws_iam_instance_profile.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_instance_profile) | resource |
| [aws_iam_policy.agent_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.agent_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.config_operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.isolated_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.isolated_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.isolated_microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.kernel_microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.logs_reader](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.runner_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.runner_roles](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.sandbox_api_user](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_role.agent](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.agent_host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.board](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.config_operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.controller_execution](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.host](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.identity_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.interrupt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated_host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated_microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.logs_reader](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.microvm_build](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.product_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.user](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.board](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.cache_broker_assume](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.controller_execution_otel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.host](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.identity_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.identity_broker_assume](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.instance_scoped_cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.interrupt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.kernel_host_guests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.microvm_build](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.product_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.teardown_service_status](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.user](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.agent](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.agent_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.agent_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.board](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.config_operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.controller_execution](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.identity_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.instance_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.kernel_microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.kernel_runner_roles](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.logs_reader](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.user_sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_internet_gateway.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/internet_gateway) | resource |
| [aws_kms_alias.hosts_ca](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.hosts_ca](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |
| [aws_lambda_alias.product_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_alias) | resource |
| [aws_lambda_function.board](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.identity_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function_url.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function_url) | resource |
| [aws_lambda_function_url.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function_url) | resource |
| [aws_lambda_function_url.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function_url) | resource |
| [aws_lambda_invocation.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_invocation) | resource |
| [aws_lambda_permission.setup_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_lambda_permission.setup_url](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_lambda_permission.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_lambda_permission.webhooks_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_lambda_permission.webhooks_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_lambda_permission.webhooks_url](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_launch_template.linux](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/launch_template) | resource |
| [aws_launch_template.windows](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/launch_template) | resource |
| [aws_nat_gateway.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/nat_gateway) | resource |
| [aws_networkfirewall_firewall.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/networkfirewall_firewall) | resource |
| [aws_networkfirewall_logging_configuration.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/networkfirewall_logging_configuration) | resource |
| [aws_rolesanywhere_profile.hosts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rolesanywhere_profile) | resource |
| [aws_route.edge](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route.private](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route.private_ipv6](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route.public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route.public_ipv6](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route) | resource |
| [aws_route_table.edge](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table) | resource |
| [aws_route_table.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table) | resource |
| [aws_route_table.private](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table) | resource |
| [aws_route_table.public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table) | resource |
| [aws_route_table_association.edge](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table_association) | resource |
| [aws_route_table_association.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table_association) | resource |
| [aws_route_table_association.private](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table_association) | resource |
| [aws_route_table_association.public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route_table_association) | resource |
| [aws_s3_bucket.cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket.substrate](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_lifecycle_configuration.cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_lifecycle_configuration.substrate](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_notification.substrate](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_notification) | resource |
| [aws_s3_bucket_ownership_controls.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_object.config](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_object) | resource |
| [aws_secretsmanager_secret.app](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret) | resource |
| [aws_secretsmanager_secret.otel_headers](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret) | resource |
| [aws_secretsmanager_secret_version.app](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret_version) | resource |
| [aws_secretsmanager_secret_version.otel_headers](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret_version) | resource |
| [aws_security_group.controller](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.sandboxes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_sns_topic.alarms](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic) | resource |
| [aws_sns_topic_policy.alarms](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic_policy) | resource |
| [aws_sns_topic_subscription.alarm_email](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic_subscription) | resource |
| [aws_sns_topic_subscription.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic_subscription) | resource |
| [aws_sqs_queue.agent_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.dead_letters](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.host_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.sandbox_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue_policy.agent_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.dead_letters](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.host_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.sandbox_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_ssm_parameter.cli](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssm_parameter) | resource |
| [aws_subnet.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_subnet.private](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_subnet.public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_vpc.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc) | resource |
| [aws_vpc_endpoint.s3](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_endpoint) | resource |
| [aws_wafv2_ip_set.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_ip_set) | resource |
| [aws_wafv2_web_acl.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl) | resource |
| [aws_wafv2_web_acl_association.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl_association) | resource |
| [terraform_data.github_check](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.network_check](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.waf_check](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| <a name="input_name"></a> [name](#input\_name) | The stack's name (the stack name of a CloudFormation install): it names every resource and tags what runs-ond launches | `string` | n/a | yes |
| <a name="input_alert_slack_webhook_url"></a> [alert\_slack\_webhook\_url](#input\_alert\_slack\_webhook\_url) | A Slack incoming webhook that gets the alarm topic's alerts (v3's AlertTopicSlackWebhookUrl); empty sends none. Kept separate from `monitoring` so it stays marked sensitive in Terraform plans | `string` | `""` | no |
| <a name="input_bootstrap"></a> [bootstrap](#input\_bootstrap) | The runs-on/bootstrap release every sandbox runs first, pinned by hash | <pre>object({<br/>    tag            = string<br/>    sha256_x64     = string<br/>    sha256_arm64   = string<br/>    sha256_windows = string<br/>  })</pre> | <pre>{<br/>  "sha256_arm64": "9fa9eda93563557a67b6ebcf3311a772c274f71bc2b6121af056b0778f185d2f",<br/>  "sha256_windows": "16b9c4c582d761ebc47a3f7f8e04d4300440e00beb80d100b859b4a7782dd118",<br/>  "sha256_x64": "a387bf964c573daabaf753d42213bfec5931b9a71d01325442253e6caa3dd115",<br/>  "tag": "v0.1.12"<br/>}</pre> | no |
| <a name="input_byoc"></a> [byoc](#input\_byoc) | BYOC enrolled hosts (docs/v4/BYOC.md): machines you own run the sandboxes of runners with backend: byoc/<group>. Adds a KMS key ($1 a month), the hosts' roles, a Roles Anywhere profile and the hosts' events queue, and turns the stack's CloudWatch alarms and metrics on | `bool` | `false` | no |
| <a name="input_config"></a> [config](#input\_config) | The stack's config ({ content = file("stack.yml") }; null leaves it to `roc stack config apply`). content is YAML or JSON (a file, or yamlencode() or jsonencode() of an object, which may name resources of the same plan, such as a security group): its github, sandbox and claude\_code sections, and the runners and images their fleets and jobs may name besides the built-in ones. Written to config/stack.yml in the stack's bucket (and in Terraform state: keep secrets out of it; the license key and other secrets are SecureString parameters under /runs-on/<stack>/secrets/, managed with `roc stack secrets`). Terraform then owns it: `roc stack config apply` refuses to change it without --force, and the next apply puts the module's back. The controller restarts on a valid change within a minute and keeps running on the previous config if a new one is refused (`roc stack config check` validates first). When null, `roc stack config apply` manages it. Clearing this input deletes the object until the controller restores the last accepted config on its next poll or start. To keep the exact object, remove aws\_s3\_object.config[0] from Terraform state before clearing the input and use --force on the first roc change. A first start without an accepted config seeds a default | <pre>object({<br/>    content = string<br/>  })</pre> | `null` | no |
| <a name="input_controller"></a> [controller](#input\_controller) | Controller ECS service and operational settings:<br/>- size: Fargate task CPU/memory ("512/1024", "1024/2048", "2048/4096", or "4096/8192").<br/>- log\_level: Controller and sandboxd log level ("debug", "info", or "warn").<br/>- maintenance\_mode: Set ECS desired count to 0 (running sandboxes continue; no new launches or terminations).<br/>- status\_page: Serve the public status page at status\_page\_url. false removes its public function URL; a make\_app stack keeps it for the App setup pages, which answer 404 once the App exists. | <pre>object({<br/>    size             = optional(string, "512/1024")<br/>    log_level        = optional(string, "info")<br/>    maintenance_mode = optional(bool, false)<br/>    status_page      = optional(bool, true)<br/>  })</pre> | `{}` | no |
| <a name="input_controller_image"></a> [controller\_image](#input\_controller\_image) | The runs-ond image (with its agents) the stack runs as an ECS service, by digest. On a released version of runs-on/terraform-aws-runs-on (?ref=v4.X.Y), this defaults to the release's image and only needs to be set to override it | `string` | `"public.ecr.aws/c5h5o9k1/runs-on/runs-on@sha256:44487a31ed42c70eee89950636347451675d21ddb56ae89e10cb4b864a979a7f"` | no |
| <a name="input_efs"></a> [efs](#input\_efs) | An EFS file system for the stack ({ file\_system\_id = "fs-..." }; null turns efs off), mounted at /mnt/efs, read and write, where extras=efs asks for it, each product in a directory of its own through an access point the module makes (/github, /sandbox, /agents). The module sets its policy (replacing any) before the controller starts, and deletes it with the stack: it refuses clients without IAM or TLS. Make its mount targets from the efs\_file\_system\_id output, which comes after the policy, and allow TCP 2049 from the VPC IPv4 CIDR or from security\_group\_id, isolated\_security\_group\_id when present, and any egress.security\_groups named by fleets or Flex. A file system made in the same configuration works: its id may be unknown at plan time | <pre>object({<br/>    file_system_id = string<br/>  })</pre> | `null` | no |
| <a name="input_env"></a> [env](#input\_env) | The env= label of the jobs the stack runs (production, as in v3, also takes jobs without one) and its fleets' env | `string` | `"production"` | no |
| <a name="input_github"></a> [github](#input\_github) | GitHub integration settings (used when "github" is in products):<br/>- organization: GitHub organization login. When set and app\_secret\_arn is empty, the module creates a GitHub App through its setup page (github\_app\_setup\_url) and uses it as the default scope for github.flex and github.fleets.<br/>- enterprise: GitHub Enterprise slug for enterprise-level runner scale sets (github.fleets). When set without organization or app\_secret\_arn, no GitHub App secret or public webhook is created and fleets default to this enterprise (authenticating via SSM /runs-on/<stack>/secrets/github/enterprise-pat until GitHub supports Enterprise GitHub Apps for runners).<br/>- url: GitHub web URL (https://github.com, a GHE.com tenant https://<name>.ghe.com, or GitHub Enterprise Server).<br/>- app\_secret\_arn: Existing Secrets Manager secret holding the GitHub App (v3's format works; note that v3 Apps need Organization permissions > Self-hosted runners: Read and write added for org fleets, and sharing an App with a live v3 stack competes over the webhook URL).<br/>- webhook: Public webhook endpoint for workflow\_job events. Null (default) enables it when the stack uses a GitHub App and disables it for enterprise-only stacks. Setting false skips the public Lambda URL, API Gateway and WAF: github.flex runs via the polling reconciler (~2-3 min pickup) and github.fleets scale sets are unaffected.<br/>- waf: Put GitHub webhooks behind a regional API Gateway and AWS WAFv2 web ACL admitting only github.com webhook IPs (github.com only). | <pre>object({<br/>    organization   = optional(string, "")<br/>    enterprise     = optional(string, "")<br/>    url            = optional(string, "https://github.com")<br/>    app_secret_arn = optional(string, "")<br/>    webhook        = optional(bool, null)<br/>    waf            = optional(bool, false)<br/>  })</pre> | `{}` | no |
| <a name="input_iam"></a> [iam](#input\_iam) | IAM boundaries, path, and assignable workload policies:<br/>- assignable\_policy\_arns: Managed IAM policy ARNs (no wildcards) that config/stack.yml policies: may attach to runners and fleets across ec2, lambda and byoc/*.<br/>- controller\_policy\_arns: Managed IAM policies attached directly to the controller's task role (v3's AppCustomPolicy).<br/>- path: IAM path for the module's roles, instance profiles and policies. Default: /runs-on/<name>/.<br/>- permissions\_boundary: Permissions boundary ARN applied to the module's IAM roles (and roles created by the controller). | <pre>object({<br/>    assignable_policy_arns = optional(list(string), [])<br/>    controller_policy_arns = optional(list(string), [])<br/>    path                   = optional(string, null)<br/>    permissions_boundary   = optional(string, null)<br/>  })</pre> | `{}` | no |
| <a name="input_monitoring"></a> [monitoring](#input\_monitoring) | CloudWatch alarms, dashboard, alerts and cost controls (set alert\_slack\_webhook\_url separately as a sensitive variable):<br/>- cloudwatch\_alarms: Enable CloudWatch alarms (always on when byoc = true).<br/>- cloudwatch\_dashboard: Create the CloudWatch dashboard (output dashboard\_url).<br/>- alarm\_email: Email address subscribed to the stack's SNS alarm topic.<br/>- alarm\_actions: Additional SNS topic ARNs notified alongside the stack's alarm topic.<br/>- job\_queue\_alarm\_seconds: p95 job queue duration threshold (seconds) for the jobs-waiting alarm (default 300).<br/>- budget\_daily\_usd: Daily AWS cost budget for the stack's sandboxes (by runners.cost\_allocation\_tag); 0 disables it.<br/>- cost\_reports: Cost Explorer report cadence ("no", "daily", "weekly", or "monthly") sent to the alarm topic. | <pre>object({<br/>    cloudwatch_alarms       = optional(bool, true)<br/>    cloudwatch_dashboard    = optional(bool, true)<br/>    alarm_email             = optional(string, "")<br/>    alarm_actions           = optional(list(string), [])<br/>    job_queue_alarm_seconds = optional(number, 300)<br/>    budget_daily_usd        = optional(number, 0)<br/>    cost_reports            = optional(string, "daily")<br/>  })</pre> | `{}` | no |
| <a name="input_network"></a> [network](#input\_network) | VPC, subnet, firewall and security group settings:<br/>- vpc\_id: Existing VPC ID (with public\_subnet\_ids); empty makes the module's own VPC.<br/>- public\_subnet\_ids: Public subnets of vpc\_id (IGW route, public IPs); empty with the module's own VPC.<br/>- private\_subnet\_ids: Private subnets of vpc\_id (NAT route) for private=true/always/only jobs (optional).<br/>- vpc\_cidr\_block: IPv4 CIDR (/16 to /20) for the module's own VPC; changing it replaces the VPC.<br/>- availability\_zone\_count: Zones for the module's own VPC (2 or 3, or null for up to 3: 3, or 2 in us-west-1).<br/>- private: "false", "true" (opt-in private=true jobs), "always" (all jobs unless private=false), or "only" (all jobs and the controller).<br/>- ipv6\_enabled: Assign IPv6 addresses to sandboxes (must stay false with firewall\_policy\_arn).<br/>- firewall\_policy\_arn: AWS Network Firewall policy ARN to filter IPv4 egress of the module's own VPC.<br/>- controller\_subnet\_ids: Subnets with a NAT route for the controller task (no public IP); empty uses public\_subnet\_ids (or private\_subnet\_ids when private = "only").<br/>- controller\_security\_group\_ids: Extra security groups attached to the controller task. | <pre>object({<br/>    vpc_id                        = optional(string, "")<br/>    public_subnet_ids             = optional(list(string), [])<br/>    private_subnet_ids            = optional(list(string), [])<br/>    vpc_cidr_block                = optional(string, "10.1.0.0/16")<br/>    availability_zone_count       = optional(number, null)<br/>    private                       = optional(string, "false")<br/>    ipv6_enabled                  = optional(bool, false)<br/>    firewall_policy_arn           = optional(string, "")<br/>    controller_subnet_ids         = optional(list(string), [])<br/>    controller_security_group_ids = optional(list(string), [])<br/>  })</pre> | `{}` | no |
| <a name="input_otel"></a> [otel](#input\_otel) | OpenTelemetry OTLP/HTTP export settings (set otel\_headers separately as a sensitive variable):<br/>- endpoint: OTLP/HTTP collector base URL (https://otlp.example.com or http:// inside the VPC); empty disables export.<br/>- temporality: Metrics temporality ("cumulative" or "delta").<br/>- resource\_attributes: Extra OTel resource attributes map (keys without =, commas or spaces; not service.*, host.id or host.name).<br/>- controller: Signals the controller exports (subset of ["metrics", "logs", "traces"]).<br/>- sandboxes: Signals every sandbox exports (subset of ["metrics", "logs", "traces"]); empty exports only when extras=otel. | <pre>object({<br/>    endpoint            = optional(string, "")<br/>    temporality         = optional(string, "cumulative")<br/>    resource_attributes = optional(map(string), {})<br/>    controller          = optional(list(string), ["metrics", "logs", "traces"])<br/>    sandboxes           = optional(list(string), [])<br/>  })</pre> | `{}` | no |
| <a name="input_otel_headers"></a> [otel\_headers](#input\_otel\_headers) | The OTLP collector's headers, key=value pairs joined with commas, percent-encoded values, as OTEL\_EXPORTER\_OTLP\_HEADERS. Kept in a secret and separate from `otel` so it stays marked sensitive in Terraform plans; every job can read it, so give an ingestion-only key | `string` | `""` | no |
| <a name="input_products"></a> [products](#input\_products) | What the stack serves: github (GitHub Actions jobs: flex from webhooks or polling, shaped by their labels, and fleets with warm pools), sandbox (sandboxes asked for through the stack's API), claude\_code (Claude Code self-hosted environments). Each corresponds to a top-level section in config/stack.yml; Lambda MicroVM roles are created automatically when github or sandbox is enabled, with zero runtime Lambda calls until a lambda runner is used | `list(string)` | <pre>[<br/>  "github"<br/>]</pre> | no |
| <a name="input_runners"></a> [runners](#input\_runners) | Default runner, cache and ECR pull-through settings:<br/>- root\_volume\_gib: Linux sandboxes' default root volume size in GiB (default 40).<br/>- encrypt\_ebs: Encrypt root EBS volumes with the account's EBS key (sticky disks are always encrypted).<br/>- spot\_circuit\_breaker: Spot off for RECOVERY minutes after TRIP interruptions within WINDOW minutes (TRIP/WINDOW/RECOVERY), or "false".<br/>- unassigned\_ceiling: sandboxd powers off after this duration without an assignment (default "1h").<br/>- mandatory\_extras: Extras enabled on every Linux runner regardless of labels (e.g. ["s3-cache"]).<br/>- custom\_tags: Extra tags on every sandbox instance and volume (at most 20, keys cannot start with "runs-on").<br/>- cost\_allocation\_tag: Tag key set to the stack's name on every sandbox instance and volume (default "stack"; empty adds none).<br/>- cache\_expiration\_in\_days: Days the cache bucket and ECR cache retain entries (default 10).<br/>- pull\_through\_prefixes: Account ECR pull-through cache repository prefixes reachable by extras=ecr-pull-through.<br/>- docker\_hub\_prefix: One of pull\_through\_prefixes mirroring registry-1.docker.io without an upstream prefix. | <pre>object({<br/>    root_volume_gib          = optional(number, 40)<br/>    encrypt_ebs              = optional(bool, false)<br/>    spot_circuit_breaker     = optional(string, "2/15/30")<br/>    unassigned_ceiling       = optional(string, "1h")<br/>    mandatory_extras         = optional(list(string), [])<br/>    custom_tags              = optional(map(string), {})<br/>    cost_allocation_tag      = optional(string, "stack")<br/>    cache_expiration_in_days = optional(number, 10)<br/>    pull_through_prefixes    = optional(list(string), [])<br/>    docker_hub_prefix        = optional(string, "")<br/>  })</pre> | `{}` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Tags on every resource the module makes (runs-ond adds the stack tag to what it launches) | `map(string)` | `{}` | no |

## Outputs

| Name | Description |
|------|-------------|
| <a name="output_agent_role_arn"></a> [agent\_role\_arn](#output\_agent\_role\_arn) | The default role of the agents' sessions (EC2) without custom policies |
| <a name="output_agent_role_name"></a> [agent\_role\_name](#output\_agent\_role\_name) | The name of agent\_role\_arn, to attach policies to it outside the stack |
| <a name="output_api_sandbox_role_arn"></a> [api\_sandbox\_role\_arn](#output\_api\_sandbox\_role\_arn) | The default role of the sandbox API's sandboxes (EC2) without custom policies |
| <a name="output_api_sandbox_role_name"></a> [api\_sandbox\_role\_name](#output\_api\_sandbox\_role\_name) | The name of api\_sandbox\_role\_arn, to attach policies to it outside the stack |
| <a name="output_bucket_name"></a> [bucket\_name](#output\_bucket\_name) | n/a |
| <a name="output_cache_bucket_name"></a> [cache\_bucket\_name](#output\_cache\_bucket\_name) | n/a |
| <a name="output_claude_code_logs_reader_role_arn"></a> [claude\_code\_logs\_reader\_role\_arn](#output\_claude\_code\_logs\_reader\_role\_arn) | Read the workload logs of Claude Code sessions only (roc --role logs-claude-code) |
| <a name="output_config_operator_policy_arn"></a> [config\_operator\_policy\_arn](#output\_config\_operator\_policy\_arn) | roc stack config's permissions and no other, for the role a CI job reads or applies the stack's config with (roc stack config --no-assume-role) |
| <a name="output_config_operator_role_arn"></a> [config\_operator\_role\_arn](#output\_config\_operator\_role\_arn) | roc's role for the stack's config only (roc --role config) |
| <a name="output_controller_security_group_id"></a> [controller\_security\_group\_id](#output\_controller\_security\_group\_id) | n/a |
| <a name="output_dashboard_url"></a> [dashboard\_url](#output\_dashboard\_url) | n/a |
| <a name="output_efs_file_system_id"></a> [efs\_file\_system\_id](#output\_efs\_file\_system\_id) | efs's file system once its policy is set, null without efs: make its mount targets with it, so that they come after the policy and go before it, and a configuration that drops efs but keeps them fails to plan |
| <a name="output_github_app_secret_arn"></a> [github\_app\_secret\_arn](#output\_github\_app\_secret\_arn) | n/a |
| <a name="output_github_app_setup_url"></a> [github\_app\_setup\_url](#output\_github\_app\_setup\_url) | Open it to create the stack's GitHub App, then install the App |
| <a name="output_github_logs_reader_role_arn"></a> [github\_logs\_reader\_role\_arn](#output\_github\_logs\_reader\_role\_arn) | Read the workload logs of GitHub jobs only (roc --role logs-github) |
| <a name="output_isolated_security_group_id"></a> [isolated\_security\_group\_id](#output\_isolated\_security\_group\_id) | The sandbox API's sandboxes' and Claude Code sessions' default security group, unless a fleet's egress.security\_groups replace it |
| <a name="output_logs_reader_policy_arn"></a> [logs\_reader\_policy\_arn](#output\_logs\_reader\_policy\_arn) | roc logs' permissions and no other (the logs of every job, sandbox and session, and the stack's), for IAM users and permission sets that only read logs (roc logs runs on your own credentials unless --role says otherwise) |
| <a name="output_logs_reader_role_arn"></a> [logs\_reader\_role\_arn](#output\_logs\_reader\_role\_arn) | roc's role for logs only (roc --role logs) |
| <a name="output_microvm_image_build_role_arn"></a> [microvm\_image\_build\_role\_arn](#output\_microvm\_image\_build\_role\_arn) | The role runs-ond builds the stack's Lambda MicroVM images with |
| <a name="output_operator_policy_arn"></a> [operator\_policy\_arn](#output\_operator\_policy\_arn) | Operator permissions for IAM users and permission sets. For sandbox API administration across owners, products or images, assume the stack's operator role with roc --role operator. |
| <a name="output_operator_role_arn"></a> [operator\_role\_arn](#output\_operator\_role\_arn) | roc's operator role (roc --role operator) |
| <a name="output_private_subnet_ids"></a> [private\_subnet\_ids](#output\_private\_subnet\_ids) | n/a |
| <a name="output_public_subnet_ids"></a> [public\_subnet\_ids](#output\_public\_subnet\_ids) | n/a |
| <a name="output_runner_role_arn"></a> [runner\_role\_arn](#output\_runner\_role\_arn) | The default role of CI jobs (EC2) whose flex section or fleet names no policies: name it in your own policies to let jobs in. Policies named in the config (from assignable\_policy\_arns) get roles of their own. Credentials copied off a sandbox keep working elsewhere until they expire |
| <a name="output_runner_role_name"></a> [runner\_role\_name](#output\_runner\_role\_name) | The name of runner\_role\_arn, to attach policies to it outside the stack |
| <a name="output_sandbox_api_url"></a> [sandbox\_api\_url](#output\_sandbox\_api\_url) | The sandbox API, /v1/sandboxes (AWS SigV4, service lambda) |
| <a name="output_sandbox_api_user_policy_arn"></a> [sandbox\_api\_user\_policy\_arn](#output\_sandbox\_api\_user\_policy\_arn) | The permissions of the people and CI roles that use API sandboxes (roc sandbox), for permission sets, IAM users and roles; each caller owns its own sandboxes |
| <a name="output_sandbox_logs_reader_role_arn"></a> [sandbox\_logs\_reader\_role\_arn](#output\_sandbox\_logs\_reader\_role\_arn) | Read the workload logs of API sandboxes only (roc --role logs-sandbox) |
| <a name="output_secrets"></a> [secrets](#output\_secrets) | SSM Parameter Store SecureString paths watched by the controller (manage with `roc stack secrets set` or `aws ssm put-parameter`; never stored in Terraform state) |
| <a name="output_security_group_id"></a> [security\_group\_id](#output\_security\_group\_id) | The CI sandboxes' default security group, unless a fleet's egress.security\_groups replace it: let your endpoints or services accept it |
| <a name="output_status_page_url"></a> [status\_page\_url](#output\_status\_page\_url) | The stack's status page, public and without secrets: health checks, a first job, where to look (null with status\_page = false) |
| <a name="output_vpc_id"></a> [vpc\_id](#output\_vpc\_id) | n/a |
| <a name="output_webhook_url"></a> [webhook\_url](#output\_webhook\_url) | The GitHub App's webhook URL |
<!-- END_TF_DOCS -->
