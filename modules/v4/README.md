# RunsOn v4 Terraform Module

Deploys a RunsOn v4 stack: the same resources and IAM as the CloudFormation template (`deploy/v4/stack.yaml` in the monorepo), as a module that composes with your own Terraform. Use it to put the stack in an existing VPC, add your security groups, endpoints or IAM permissions boundary, and tag everything your way.

- Network: leave `vpc_id` empty and the module makes a VPC over up to three availability zones (`availability_zone_count`: 2 in us-west-1, or 2 or 3 to force it): a public subnet in each (and, with `private` set, a private subnet in each, behind one NAT gateway). A VPC the module made with two zones gets the third zone's subnets on the next apply and keeps the others. Or give `vpc_id` with `public_subnet_ids` (and optionally `private_subnet_ids`), and run the controller in your NAT subnets with `controller_subnet_ids`.
- GitHub App: give `github_app_secret_arn` (a v3 stack's secret works), or leave it empty and open the `github_app_setup_url` output to create the App in `github_organization`.
- Status: the `status_page_url` output is the stack's status page (health checks, a first job, troubleshooting links).
- BYOC: `byoc = true` (the template's `BYOC=true`) lets machines you own run the jobs of runners with `backend: byoc/<group>`: bare metal or Macs enrolled with `roc stack byoc add`, or the instances of the examples below.
- macOS runners: [`examples/ec2-mac-hosts`](examples/ec2-mac-hosts) allocates EC2 Mac Dedicated Hosts that enroll with a stack as hosts.
- Linux runners on your own instances: [`examples/ec2-nitro-hosts`](examples/ec2-nitro-hosts) launches EC2 instances that enroll as hosts and run each job in a Nitro Sandbox, with overflow to the stack's EC2 runners. [`examples/ec2-nitro-hosts-autoscaling`](examples/ec2-nitro-hosts-autoscaling) makes them an Auto Scaling group that follows the pool's jobs, on on-demand or spot instances (`spot = true`: an interrupted host's jobs rerun on-demand).
- EFS: `efs` gives the stack a file system that `extras=efs` mounts, each product in a directory of its own. The module sets the file system's policy (IAM and TLS mounts only) before the controller starts, and deletes it on destroy; the file system and its mount targets are yours, as in the second example below.
- Config: `config` holds the stack's `github`, `sandbox` and `claude_code` sections, and the runners and images their fleets and the jobs may name besides the built-in ones. It is written to `config/stack.yml` in the stack's bucket, and the controller restarts with a change within a minute; it keeps running on the previous config when it refuses the new one (`roc stack config check stack.yml` validates a file before `apply`). Terraform owns that file: its next apply puts back a change made elsewhere, and `roc stack config apply` refuses one without `--force`. Without `config`, the controller writes a default config (no pools) on its first start, and `roc stack config apply` manages it. To hand a config over to roc, take it out of the state before emptying `config` (`terraform state rm 'module.runs_on.aws_s3_object.config[0]'`): emptying it alone deletes `config/stack.yml`, and the stack goes back to the default config. The first `roc stack config apply` after that needs `--force`.

```hcl
module "runs_on" {
  source = "github.com/runs-on/terraform-aws-runs-on//modules/v4?ref=release/v4.0.0-rc.2"

  name                = "runs-on-v4"
  github_organization = "my-org"

  vpc_id             = module.vpc.vpc_id
  public_subnet_ids  = module.vpc.public_subnets
  private_subnet_ids = module.vpc.private_subnets
  tags               = { team = "ci" }

  config = file("${path.module}/stack.yml")
}
```

With an EFS file system, made beside the module (its id may be unknown when Terraform plans):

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

# NFS from the stack's sandboxes alone: the CI jobs' group, and the isolated
# one (the sandbox API's sandboxes, the agents' sessions) when it exists.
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
  flex:               # label-shaped jobs; without it, fleet jobs only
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
| [aws_cloudwatch_log_group.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.controller](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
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
| [aws_cloudwatch_metric_alarm.hosts_full](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.promql](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_dynamodb_resource_policy.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_resource_policy) | resource |
| [aws_dynamodb_table.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/dynamodb_table) | resource |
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
| [aws_iam_policy.microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.runner_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.runner_roles](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_policy.sandbox_api_user](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_role.agent](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.agent_host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.config_operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.controller_execution](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.host](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.interrupt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated_host_guest](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.isolated_microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.microvm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.microvm_build](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.sandboxes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.cache_broker_assume](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.controller_execution_otel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.host](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.instance_scoped_cache](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.interrupt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.kernel_host_guests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.microvm_build](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.teardown](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.agent](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.agent_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.agent_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.config_operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.controller_execution](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.instance_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_host_guest_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.isolated_microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.kernel](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.kernel_runner_roles](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.microvm_base](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.operator](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.resolver](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.sandbox_api](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.sandboxes](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.setup](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.slack_alerts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_internet_gateway.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/internet_gateway) | resource |
| [aws_kms_alias.hosts_ca](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.hosts_ca](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |
| [aws_lambda_function.cache_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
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
| [aws_sqs_queue.agent_events_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.ec2_events_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.host_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.sandbox_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.sandbox_requests_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.webhooks_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue_policy.agent_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.agent_events_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.ec2_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.ec2_events_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.host_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.sandbox_requests](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.sandbox_requests_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.webhooks_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_ssm_parameter.cli](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssm_parameter) | resource |
| [aws_subnet.firewall](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_subnet.private](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_subnet.public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/subnet) | resource |
| [aws_vpc.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc) | resource |
| [aws_vpc_endpoint.s3](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_endpoint) | resource |
| [aws_wafv2_ip_set.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_ip_set) | resource |
| [aws_wafv2_web_acl.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl) | resource |
| [aws_wafv2_web_acl_association.webhooks](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl_association) | resource |
| [terraform_data.network_check](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.waf_check](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| <a name="input_name"></a> [name](#input\_name) | The stack's name (the stack name of a CloudFormation install): it names every resource and tags what runs-ond launches | `string` | n/a | yes |
| <a name="input_alarm_actions"></a> [alarm\_actions](#input\_alarm\_actions) | More alarm and OK actions (SNS topics), besides the stack's topic | `list(string)` | `[]` | no |
| <a name="input_alarm_email"></a> [alarm\_email](#input\_alarm\_email) | Email address subscribed to the stack's alarms (confirm the subscription email) | `string` | `""` | no |
| <a name="input_alert_slack_webhook_url"></a> [alert\_slack\_webhook\_url](#input\_alert\_slack\_webhook\_url) | A Slack incoming webhook that gets the alarm topic's alerts (v3's AlertTopicSlackWebhookUrl); empty sends none | `string` | `""` | no |
| <a name="input_assignable_policy_arns"></a> [assignable\_policy\_arns](#input\_assignable\_policy\_arns) | Managed IAM policies the stack's config may give to its runners and fleets across ec2, lambda and byoc/* (github, sandbox, claude\_code), by name or ARN: the controller makes a role for each workload shape that names some, with its policies and that product's base policy. The controller sets these roles' trust, so list only policies you would give the controller itself. Empty makes none | `list(string)` | `[]` | no |
| <a name="input_availability_zone_count"></a> [availability\_zone\_count](#input\_availability\_zone\_count) | Availability zones of the module's own VPC (without vpc\_id), each with a public subnet, and a private and a firewall subnet when those are on. Runners launch in whichever zone has capacity, so 3 finds spot and on-demand capacity more often. Unset (null), up to three of the region's zones: 3, or 2 in us-west-1; 2 or 3 forces the count, and the plan stops in a region with fewer. A VPC made with two gets the third zone's subnets on the next apply, and keeps its other subnets | `number` | `null` | no |
| <a name="input_bootstrap"></a> [bootstrap](#input\_bootstrap) | The runs-on/bootstrap release every sandbox runs first, pinned by hash | <pre>object({<br/>    tag            = string<br/>    sha256_x64     = string<br/>    sha256_arm64   = string<br/>    sha256_windows = string<br/>  })</pre> | <pre>{<br/>  "sha256_arm64": "9fa9eda93563557a67b6ebcf3311a772c274f71bc2b6121af056b0778f185d2f",<br/>  "sha256_windows": "16b9c4c582d761ebc47a3f7f8e04d4300440e00beb80d100b859b4a7782dd118",<br/>  "sha256_x64": "a387bf964c573daabaf753d42213bfec5931b9a71d01325442253e6caa3dd115",<br/>  "tag": "v0.1.12"<br/>}</pre> | no |
| <a name="input_budget_daily_usd"></a> [budget\_daily\_usd](#input\_budget\_daily\_usd) | A daily AWS cost budget for the stack's sandboxes, by the cost allocation tag (which the controller activates in Billing when the account may), alerting the alarm topic above it (v3's AppBudgetDailyUsd); 0 makes none | `number` | `0` | no |
| <a name="input_byoc"></a> [byoc](#input\_byoc) | BYOC enrolled hosts (docs/v4/BYOC.md): machines you own run the sandboxes of runners with backend: byoc/<group>. Adds a KMS key ($1 a month), the hosts' roles, a Roles Anywhere profile and the hosts' events queue, and turns the stack's alarms on (cloudwatch\_alarms), with the controller's CloudWatch metrics | `bool` | `false` | no |
| <a name="input_cache_expiration_in_days"></a> [cache\_expiration\_in\_days](#input\_cache\_expiration\_in\_days) | Days the cache bucket keeps Magic Cache entries | `number` | `10` | no |
| <a name="input_canary"></a> [canary](#input\_canary) | A sandbox of the default runner that runs `true`, started a minute after each controller start and then every 30 minutes while no work starts (about $1 a month on a stack with no work at all): proves the stack still starts work, on the status page and by the canary-failing alarm | `bool` | `true` | no |
| <a name="input_cloudwatch_alarms"></a> [cloudwatch\_alarms](#input\_cloudwatch\_alarms) | The stack's alarms (up to 18 with byoc, about $2.70 a month), to alarm\_email and alert\_slack\_webhook\_url. Recommended for every stack but a dev or test one, and always on with byoc. With this or cloudwatch\_dashboard, the controller's metrics go to CloudWatch (OTLP, about $0.50 a GB); with neither, the logs (which roc reads) and the collector's copy (otel\_controller) stay | `bool` | `true` | no |
| <a name="input_cloudwatch_dashboard"></a> [cloudwatch\_dashboard](#input\_cloudwatch\_dashboard) | The stack's CloudWatch dashboard (output dashboard\_url): $3 a month past the account's first three | `bool` | `true` | no |
| <a name="input_config"></a> [config](#input\_config) | The stack's config, YAML or JSON (file("stack.yml"), or jsonencode() of an object): its github, sandbox and claude\_code sections, and the runners and images they and the jobs may name besides the built-in ones (runs-on.yml's format). Written to config/stack.yml in the stack's bucket (and in the Terraform state: no secrets; the license key and other secrets are SecureString parameters under /runs-on/v4/<env>/). Terraform then owns it: roc stack config apply refuses to change it without --force, and the next apply puts the module's back. The controller restarts with a change within a minute, and keeps running on the previous config when it refuses the new one (roc stack config check validates a file first). Empty: the config is roc stack config apply's, and the controller writes a default one (no pools) on its first start | `string` | `""` | no |
| <a name="input_controller_image"></a> [controller\_image](#input\_controller\_image) | The runs-ond image (with its agents) the stack runs as an ECS service, by digest; a release names it | `string` | `"public.ecr.aws/c5h5o9k1/runs-on/runs-on@sha256:59b73876e97960d6127a95bcdcbff08a71585e9a119486a3249c98939a8cbc0c"` | no |
| <a name="input_controller_policy_arns"></a> [controller\_policy\_arns](#input\_controller\_policy\_arns) | Managed IAM policies added to the controller's role (v3's AppCustomPolicy) | `list(string)` | `[]` | no |
| <a name="input_controller_security_group_ids"></a> [controller\_security\_group\_ids](#input\_controller\_security\_group\_ids) | Security groups added to the controller task's (outbound only), for your endpoints or egress rules | `list(string)` | `[]` | no |
| <a name="input_controller_size"></a> [controller\_size](#input\_controller\_size) | The controller task's CPU units and memory (MiB), CPU/MEMORY | `string` | `"512/1024"` | no |
| <a name="input_controller_subnet_ids"></a> [controller\_subnet\_ids](#input\_controller\_subnet\_ids) | Subnets for the controller task, with a NAT route (it then gets no public IP). Empty: the public subnets, with a public IP | `list(string)` | `[]` | no |
| <a name="input_cost_allocation_tag"></a> [cost\_allocation\_tag](#input\_cost\_allocation\_tag) | The tag key whose value is the stack's name on every sandbox's instance and volumes, as v3, for cost allocation (set default\_tags on your provider for the module's own resources); empty adds none | `string` | `"stack"` | no |
| <a name="input_cost_reports"></a> [cost\_reports](#input\_cost\_reports) | v3's cost report of the stack's last two weeks (Cost Explorer, by the cost allocation tag), sent to the alarm topic (alarm\_email, alert\_slack\_webhook\_url) at 00:05 UTC every day, Monday or first of the month: daily, weekly, monthly, or no | `string` | `"daily"` | no |
| <a name="input_docker_hub_prefix"></a> [docker\_hub\_prefix](#input\_docker\_hub\_prefix) | The one of pull\_through\_prefixes whose rule mirrors registry-1.docker.io without an upstream prefix; extras=ecr-pull-through then sends the job's Docker Hub pulls through it. Empty sends none | `string` | `""` | no |
| <a name="input_efs"></a> [efs](#input\_efs) | An EFS file system for the stack ({ file\_system\_id = "fs-..." }; null turns efs off), mounted at /mnt/efs, read and write, where extras=efs asks for it (a job's label, a sandbox's machine.extras, an agent's runner), each product in a directory of its own through an access point the module makes: /github for jobs, /sandbox for the sandbox API's EC2 sandboxes, /agents for the agents' sessions. The module sets its policy (replacing any) before the controller starts, and deletes it with the stack: it refuses clients without IAM or TLS. Make its mount targets from the efs\_file\_system\_id output, which comes after the policy (on the apply that adds them, a job that asks for efs before they exist fails to mount), and let them accept NFS from the CI sandboxes' security group (output security\_group\_id) and, with the sandbox API or agents, from the isolated sandboxes' (isolated\_security\_group\_id). A file system made in the same configuration works: its id may be unknown at plan time | <pre>object({<br/>    file_system_id = string<br/>  })</pre> | `null` | no |
| <a name="input_enable_waf"></a> [enable\_waf](#input\_enable\_waf) | v3's EnableWAF: GitHub's webhooks reach the stack through a regional API Gateway and AWS WAFv2 web ACL that admits only GitHub's webhook addresses (github.com only) | `bool` | `false` | no |
| <a name="input_encrypt_ebs"></a> [encrypt\_ebs](#input\_encrypt\_ebs) | Encrypt the sandboxes' root volumes with the account's EBS key (about 10 s more at boot); sticky disks are always encrypted | `bool` | `false` | no |
| <a name="input_env"></a> [env](#input\_env) | The env= label of the jobs the stack runs (production, as in v3, also takes jobs without one), its pools' env and its /runs-on/v4/<env>/ parameters | `string` | `"production"` | no |
| <a name="input_github_app_secret_arn"></a> [github\_app\_secret\_arn](#input\_github\_app\_secret\_arn) | Secrets Manager secret holding the GitHub App github uses (v3's format, so a v3 stack's works). Empty, the module creates one through its setup page (the github\_app\_setup\_url output) | `string` | `""` | no |
| <a name="input_github_organization"></a> [github\_organization](#input\_github\_organization) | The GitHub organization whose jobs the stack runs. Its setup page creates the GitHub App there, and takes no App another owner holds | `string` | `""` | no |
| <a name="input_github_url"></a> [github\_url](#input\_github\_url) | Where the GitHub App lives: https://github.com, a GHE.com tenant (https://<name>.ghe.com) or a GitHub Enterprise Server | `string` | `"https://github.com"` | no |
| <a name="input_github_webhook"></a> [github\_webhook](#input\_github\_webhook) | Public webhook endpoint for GitHub workflow\_job events (when github is in products). When false, no public webhook Lambda URL, API Gateway or WAF is created: github.flex jobs still run via the polling reconciler (~2-3 min pickup delay), while github.fleets runner scale sets are unaffected | `bool` | `true` | no |
| <a name="input_iam_path"></a> [iam\_path](#input\_iam\_path) | Path of the module's IAM roles, instance profiles and policies. Default: /runs-on/<name>/, so that a policy can name all of a stack's roles (arn:aws:iam::<account>:role/runs-on/<name>/*) | `string` | `null` | no |
| <a name="input_ipv6_enabled"></a> [ipv6\_enabled](#input\_ipv6\_enabled) | Give the sandboxes an IPv6 address too, as v3 (off may help with Docker Hub rate limits; private sandboxes then also leave through an egress-only gateway, not the NAT's static IP). With vpc\_id, its subnets need IPv6 CIDRs | `bool` | `false` | no |
| <a name="input_job_queue_alarm_seconds"></a> [job\_queue\_alarm\_seconds](#input\_job\_queue\_alarm\_seconds) | The jobs-waiting alarm fires when the job queue time p95 stays above this | `number` | `300` | no |
| <a name="input_log_level"></a> [log\_level](#input\_log\_level) | The controller's and sandboxd's log level (v3's LoggerLevel): debug, info or warn | `string` | `"info"` | no |
| <a name="input_maintenance_mode"></a> [maintenance\_mode](#input\_maintenance\_mode) | Stop the controller (desired count 0), as v3; sandboxes keep running, and nothing new launches or ends until it is off again | `bool` | `false` | no |
| <a name="input_mandatory_extras"></a> [mandatory\_extras](#input\_mandatory\_extras) | Extras on for every Linux runner whatever its labels (s3-cache, git-cache...), as v3's MandatoryExtras | `list(string)` | `[]` | no |
| <a name="input_network_firewall_policy_arn"></a> [network\_firewall\_policy\_arn](#input\_network\_firewall\_policy\_arn) | An AWS Network Firewall policy (yours, with its rule groups) to filter the module's own VPC's egress, as v3: one firewall endpoint per zone (about $0.40/h each, plus data); S3 still takes the gateway endpoint; IPv6 is not filtered, so ipv6\_enabled must stay false | `string` | `""` | no |
| <a name="input_otel_controller"></a> [otel\_controller](#input\_otel\_controller) | What the controller sends the collector: metrics, logs, traces (one trace per sandbox). CloudWatch keeps its logs, and its metrics unless both cloudwatch\_alarms and cloudwatch\_dashboard are false | `list(string)` | <pre>[<br/>  "metrics",<br/>  "logs",<br/>  "traces"<br/>]</pre> | no |
| <a name="input_otel_endpoint"></a> [otel\_endpoint](#input\_otel\_endpoint) | An OTLP/HTTP collector's base URL (https://otlp.example.com, or http:// inside the VPC), v3's OtelExporterEndpoint. Empty sends nothing, and extras=otel exports nothing | `string` | `""` | no |
| <a name="input_otel_headers"></a> [otel\_headers](#input\_otel\_headers) | The collector's headers, key=value pairs joined with commas, percent-encoded values, as OTEL\_EXPORTER\_OTLP\_HEADERS. Kept in a secret; every job can read it, so give an ingestion-only key | `string` | `""` | no |
| <a name="input_otel_resource_attributes"></a> [otel\_resource\_attributes](#input\_otel\_resource\_attributes) | Resource attributes on everything the collector gets from the stack (the controller and the sandboxes), v3's otel\_resource\_attributes as a map ({ team = "ci" }): one value for the whole stack, under RunsOn's own; not service.*, host.id or host.name. CloudWatch does not get them | `map(string)` | `{}` | no |
| <a name="input_otel_sandboxes"></a> [otel\_sandboxes](#input\_otel\_sandboxes) | What every sandbox sends the collector: metrics (the host's, for GitHub jobs), logs (sandboxd's), traces (in the sandbox's trace; jobs get TRACEPARENT). Empty: only jobs with extras=otel, as v3 | `list(string)` | `[]` | no |
| <a name="input_otel_temporality"></a> [otel\_temporality](#input\_otel\_temporality) | Metrics temporality: cumulative (Prometheus-style backends) or delta (SigNoz, Datadog) | `string` | `"cumulative"` | no |
| <a name="input_permissions_boundary"></a> [permissions\_boundary](#input\_permissions\_boundary) | A permissions boundary for the module's IAM roles | `string` | `null` | no |
| <a name="input_private"></a> [private](#input\_private) | Private networking, as v3: "true", private=true jobs launch in private subnets (a static egress IP); "always", every job but private=false ones; "only", every job and the controller (unless controller\_subnet\_ids). With the module's own VPC, it adds a private subnet in each zone, all behind one NAT gateway in the first (NAT costs, one static egress IP); with yours, give private\_subnet\_ids | `string` | `"false"` | no |
| <a name="input_private_subnet_ids"></a> [private\_subnet\_ids](#input\_private\_subnet\_ids) | Subnets of vpc\_id with a NAT route, for private=true jobs (optional) | `list(string)` | `[]` | no |
| <a name="input_products"></a> [products](#input\_products) | What the stack serves: github (GitHub Actions jobs: flex from webhooks or polling, shaped by their labels, and fleets with warm pools), sandbox (sandboxes asked for through the stack's API), claude\_code (Claude Code self-hosted environments). Each corresponds to a top-level section in config/stack.yml; Lambda MicroVM roles are created automatically when github or sandbox is enabled, with zero runtime Lambda calls until a lambda runner is used | `list(string)` | <pre>[<br/>  "github",<br/>  "sandbox"<br/>]</pre> | no |
| <a name="input_public_subnet_ids"></a> [public\_subnet\_ids](#input\_public\_subnet\_ids) | Public subnets of vpc\_id (a route to an internet gateway, public IPs), where sandboxes launch; empty with the module's own VPC | `list(string)` | `[]` | no |
| <a name="input_pull_through_prefixes"></a> [pull\_through\_prefixes](#input\_pull\_through\_prefixes) | Repository prefixes of the account's ECR pull-through rules (docker-hub, ghcr, ...), which extras=ecr-pull-through pulls through; the role reaches <prefix>/* only. The rules stay yours | `list(string)` | `[]` | no |
| <a name="input_root_volume_gib"></a> [root\_volume\_gib](#input\_root\_volume\_gib) | Linux sandboxes' default root volume size (GiB) | `number` | `40` | no |
| <a name="input_runner_custom_tags"></a> [runner\_custom\_tags](#input\_runner\_custom\_tags) | Tags of every sandbox's instance and volumes, as v3's RunnerCustomTags (keys cannot start with runs-on, at most 20) | `map(string)` | `{}` | no |
| <a name="input_sandbox_security_group_ids"></a> [sandbox\_security\_group\_ids](#input\_sandbox\_security\_group\_ids) | Security groups added to the sandboxes' for CI jobs, for your endpoints, EFS or peered services (their inbound rules open the sandboxes too, local servers included). The sandbox API's sandboxes and the agents' sessions (isolated) never get them | `list(string)` | `[]` | no |
| <a name="input_spot_circuit_breaker"></a> [spot\_circuit\_breaker](#input\_spot\_circuit\_breaker) | Spot off for RECOVERY minutes after TRIP interruptions within WINDOW minutes (TRIP/WINDOW/RECOVERY), or false | `string` | `"2/15/30"` | no |
| <a name="input_status_page"></a> [status\_page](#input\_status\_page) | The stack's public status page (output status\_page\_url): health checks, states and counts only. false answers 404 (the App setup pages still work while the stack has no App) | `bool` | `true` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Tags on every resource the module makes (runs-ond adds the stack tag to what it launches) | `map(string)` | `{}` | no |
| <a name="input_unassigned_ceiling"></a> [unassigned\_ceiling](#input\_unassigned\_ceiling) | sandboxd powers off after this long without an assignment | `string` | `"1h"` | no |
| <a name="input_vpc_cidr_block"></a> [vpc\_cidr\_block](#input\_vpc\_cidr\_block) | The module's own VPC (without vpc\_id), /16 to /20, not overlapping VPCs it will peer with; changing it replaces the VPC | `string` | `"10.1.0.0/16"` | no |
| <a name="input_vpc_id"></a> [vpc\_id](#input\_vpc\_id) | An existing VPC, with public\_subnet\_ids; empty makes the module's own VPC (vpc\_cidr\_block, private) | `string` | `""` | no |

## Outputs

| Name | Description |
|------|-------------|
| <a name="output_agent_role_arn"></a> [agent\_role\_arn](#output\_agent\_role\_arn) | The default role of the agents' sessions (EC2) without custom policies |
| <a name="output_agent_role_name"></a> [agent\_role\_name](#output\_agent\_role\_name) | The name of agent\_role\_arn, to attach policies to it outside the stack |
| <a name="output_api_sandbox_role_arn"></a> [api\_sandbox\_role\_arn](#output\_api\_sandbox\_role\_arn) | The default role of the sandbox API's sandboxes (EC2) without custom policies |
| <a name="output_api_sandbox_role_name"></a> [api\_sandbox\_role\_name](#output\_api\_sandbox\_role\_name) | The name of api\_sandbox\_role\_arn, to attach policies to it outside the stack |
| <a name="output_bucket_name"></a> [bucket\_name](#output\_bucket\_name) | n/a |
| <a name="output_cache_bucket_name"></a> [cache\_bucket\_name](#output\_cache\_bucket\_name) | n/a |
| <a name="output_config_operator_policy_arn"></a> [config\_operator\_policy\_arn](#output\_config\_operator\_policy\_arn) | roc stack config's permissions and no other, for the role a CI job reads or applies the stack's config with (roc stack config --no-assume-role) |
| <a name="output_config_operator_role_arn"></a> [config\_operator\_role\_arn](#output\_config\_operator\_role\_arn) | roc's role for the stack's config only (roc --role config) |
| <a name="output_controller_security_group_id"></a> [controller\_security\_group\_id](#output\_controller\_security\_group\_id) | n/a |
| <a name="output_dashboard_url"></a> [dashboard\_url](#output\_dashboard\_url) | n/a |
| <a name="output_efs_file_system_id"></a> [efs\_file\_system\_id](#output\_efs\_file\_system\_id) | efs's file system once its policy is set, null without efs: make its mount targets with it, so that they come after the policy and go before it, and a configuration that drops efs but keeps them fails to plan |
| <a name="output_github_app_secret_arn"></a> [github\_app\_secret\_arn](#output\_github\_app\_secret\_arn) | n/a |
| <a name="output_github_app_setup_url"></a> [github\_app\_setup\_url](#output\_github\_app\_setup\_url) | Open it to create the stack's GitHub App, then install the App |
| <a name="output_isolated_security_group_id"></a> [isolated\_security\_group\_id](#output\_isolated\_security\_group\_id) | The sandbox API's sandboxes' and the agents' sessions' only security group; let only what they may reach accept it, such as EFS's mount targets |
| <a name="output_microvm_image_build_role_arn"></a> [microvm\_image\_build\_role\_arn](#output\_microvm\_image\_build\_role\_arn) | The role runs-ond builds the stack's Lambda MicroVM images with |
| <a name="output_operator_policy_arn"></a> [operator\_policy\_arn](#output\_operator\_policy\_arn) | The operator's permissions (every roc command), for IAM users and permission sets. Note: roc stack images build and roc stack images rm require assuming operator\_role\_arn (roc --role operator), because the sandbox API checks the caller's role ARN |
| <a name="output_operator_role_arn"></a> [operator\_role\_arn](#output\_operator\_role\_arn) | roc's operator role (roc --role operator) |
| <a name="output_private_subnet_ids"></a> [private\_subnet\_ids](#output\_private\_subnet\_ids) | n/a |
| <a name="output_public_subnet_ids"></a> [public\_subnet\_ids](#output\_public\_subnet\_ids) | n/a |
| <a name="output_runner_role_arn"></a> [runner\_role\_arn](#output\_runner\_role\_arn) | The default role of CI jobs (EC2) whose flex section or fleet names no policies: name it in your own policies to let jobs in. Policies named in the config (from assignable\_policy\_arns) get roles of their own. Credentials copied off a sandbox keep working elsewhere until they expire |
| <a name="output_runner_role_name"></a> [runner\_role\_name](#output\_runner\_role\_name) | The name of runner\_role\_arn, to attach policies to it outside the stack |
| <a name="output_sandbox_api_url"></a> [sandbox\_api\_url](#output\_sandbox\_api\_url) | The sandbox API, /v1/sandboxes (AWS SigV4, service lambda) |
| <a name="output_sandbox_api_user_policy_arn"></a> [sandbox\_api\_user\_policy\_arn](#output\_sandbox\_api\_user\_policy\_arn) | The sandbox operator's permissions (roc on API sandboxes), for IAM users and permission sets |
| <a name="output_sandbox_api_user_role_arn"></a> [sandbox\_api\_user\_role\_arn](#output\_sandbox\_api\_user\_role\_arn) | roc's role for API sandboxes only (roc --role sandboxes) |
| <a name="output_security_group_id"></a> [security\_group\_id](#output\_security\_group\_id) | The CI sandboxes' security group: let your endpoints, EFS or services accept it |
| <a name="output_status_page_url"></a> [status\_page\_url](#output\_status\_page\_url) | The stack's status page, public and without secrets: health checks, a first job, where to look (404 with status\_page = false) |
| <a name="output_vpc_id"></a> [vpc\_id](#output\_vpc\_id) | n/a |
| <a name="output_webhook_url"></a> [webhook\_url](#output\_webhook\_url) | The GitHub App's webhook URL |
<!-- END_TF_DOCS -->