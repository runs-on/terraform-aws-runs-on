# The module grants what the CloudFormation template grants
# (deploy/v4/stack.yaml): tests/iam.json is the template's IAM, every feature
# on, written and checked by internal/v4contract (go test -update). Each
# resource a policy names is "LID<the template's logical id>" here, compared
# as "<logical id>".

mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d"] }
  }
  # Valid ARNs, which the provider checks.
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:t" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/r" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/p" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/p" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:123456789012:function:f" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:g" }
  }
  mock_resource "aws_wafv2_ip_set" {
    defaults = { arn = "arn:aws:wafv2:us-east-1:123456789012:regional/ipset/s/1" }
  }
  mock_resource "aws_wafv2_web_acl" {
    defaults = { arn = "arn:aws:wafv2:us-east-1:123456789012:regional/webacl/s/1" }
  }
  mock_resource "aws_api_gateway_rest_api" {
    defaults = { execution_arn = "arn:aws:execute-api:us-east-1:123456789012:a" }
  }
  mock_resource "aws_api_gateway_stage" {
    defaults = { arn = "arn:aws:apigateway:us-east-1::/restapis/a/stages/webhooks" }
  }
  mock_resource "aws_ecs_cluster" {
    defaults = { arn = "arn:aws:ecs:us-east-1:123456789012:cluster/c" }
  }
  mock_resource "aws_ecs_task_definition" {
    defaults = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/t:1" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000", key_id = "00000000-0000-0000-0000-000000000000" }
  }
  mock_resource "aws_rolesanywhere_profile" {
    defaults = { arn = "arn:aws:rolesanywhere:us-east-1:123456789012:profile/00000000-0000-0000-0000-000000000000" }
  }
  # The firewall's endpoints, which the network reads.
  mock_resource "aws_networkfirewall_firewall" {
    defaults = {
      arn = "arn:aws:network-firewall:us-east-1:123456789012:firewall/f"
      firewall_status = [{ sync_states = [
        { availability_zone = "us-east-1a", attachment = [{ endpoint_id = "vpce-0a", subnet_id = "subnet-a", status = "READY", status_message = "" }] },
        { availability_zone = "us-east-1b", attachment = [{ endpoint_id = "vpce-0b", subnet_id = "subnet-b", status = "READY", status_message = "" }] },
        { availability_zone = "us-east-1c", attachment = [{ endpoint_id = "vpce-0c", subnet_id = "subnet-c", status = "READY", status_message = "" }] },
      ], capacity_usage_summary = [], configuration_sync_state_summary = "", status = "READY", transit_gateway_attachment_sync_states = [] }]
    }
  }
}

override_resource {
  target = aws_s3_bucket.substrate
  values = { arn = "arn:aws:s3:::LIDBucket" }
}
override_resource {
  target = aws_s3_bucket.cache
  values = { arn = "arn:aws:s3:::LIDCacheBucket" }
}
override_resource {
  target = aws_dynamodb_table.state
  values = { arn = "arn:aws:dynamodb:us-east-1:123456789012:table/LIDStateTable" }
}
override_resource {
  target = aws_dynamodb_table.vault
  values = { arn = "arn:aws:dynamodb:us-east-1:123456789012:table/LIDVaultTable" }
}
override_resource {
  target = aws_sqs_queue.dead_letters
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDDeadLetterQueue" }
}
override_resource {
  target = aws_sqs_queue.agent_events
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDAgentEventsQueue" }
}
override_resource {
  target = aws_sqs_queue.ec2_events
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDEC2EventsQueue" }
}
override_resource {
  target = aws_sqs_queue.webhooks
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDWebhooksQueue" }
}
override_resource {
  target = aws_sqs_queue.sandbox_requests
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDSandboxRequestsQueue" }
}
override_resource {
  target = aws_cloudwatch_event_rule.ec2_events
  values = { arn = "arn:aws:events:us-east-1:123456789012:rule/LIDEC2EventsRule" }
}
override_resource {
  target = aws_ecr_repository.cache
  values = { arn = "arn:aws:ecr:us-east-1:123456789012:repository/LIDEcrCache" }
}
override_resource {
  target = aws_efs_access_point.github
  values = { arn = "arn:aws:elasticfilesystem:us-east-1:123456789012:access-point/LIDEfsGitHubAccessPoint" }
}
override_resource {
  target = aws_efs_access_point.sandbox
  values = { arn = "arn:aws:elasticfilesystem:us-east-1:123456789012:access-point/LIDEfsSandboxAccessPoint" }
}
override_resource {
  target = aws_efs_access_point.agents
  values = { arn = "arn:aws:elasticfilesystem:us-east-1:123456789012:access-point/LIDEfsAgentsAccessPoint" }
}
override_resource {
  target = aws_iam_role.instance
  values = { arn = "arn:aws:iam::123456789012:role/LIDRunnerRole" }
}
override_resource {
  target = aws_sns_topic.alarms
  values = { arn = "arn:aws:sns:us-east-1:123456789012:LIDAlarmTopic" }
}
override_resource {
  target = aws_iam_role.cache_broker
  values = { arn = "arn:aws:iam::123456789012:role/LIDCacheBrokerFunctionRole" }
}
override_resource {
  target = aws_iam_role.user
  values = { arn = "arn:aws:iam::123456789012:role/LIDUserRole" }
}
override_resource {
  target = aws_iam_role.identity_broker
  values = { arn = "arn:aws:iam::123456789012:role/LIDIdentityBrokerFunctionRole" }
}
override_resource {
  target = aws_iam_role.isolated
  values = { arn = "arn:aws:iam::123456789012:role/LIDApiSandboxRole", unique_id = "LIDApiSandboxRole" }
}
override_resource {
  target = aws_iam_role.agent
  values = { arn = "arn:aws:iam::123456789012:role/LIDAgentRole", unique_id = "LIDAgentRole" }
}
override_resource {
  target = aws_iam_role.microvm
  values = { arn = "arn:aws:iam::123456789012:role/LIDRunnerMicrovmRole", unique_id = "LIDRunnerMicrovmRole" }
}
override_resource {
  target = aws_iam_role.isolated_microvm
  values = { arn = "arn:aws:iam::123456789012:role/LIDApiSandboxMicrovmRole", unique_id = "LIDApiSandboxMicrovmRole" }
}
override_resource {
  target = aws_iam_role.kernel
  values = { arn = "arn:aws:iam::123456789012:role/LIDControllerRole" }
}
override_resource {
  target = aws_iam_role.controller_execution
  values = { arn = "arn:aws:iam::123456789012:role/LIDControllerExecutionRole" }
}
override_resource {
  target = aws_ecs_cluster.this
  values = { arn = "arn:aws:ecs:us-east-1:123456789012:cluster/LIDControllerCluster" }
}
override_resource {
  target = aws_iam_role.microvm_build
  values = { arn = "arn:aws:iam::123456789012:role/LIDMicrovmImageBuildRole" }
}
override_resource {
  target = aws_lambda_function.resolver
  values = { arn = "arn:aws:lambda:us-east-1:123456789012:function:LIDResolverFunction" }
}
override_resource {
  target = aws_iam_role.interrupt
  values = { arn = "arn:aws:iam::123456789012:role/LIDSpotInterruptionRole" }
}
override_resource {
  target = aws_iam_policy.operator
  values = { arn = "arn:aws:iam::123456789012:policy/LIDOperatorPolicy" }
}
override_resource {
  target = aws_iam_policy.config_operator
  values = { arn = "arn:aws:iam::123456789012:policy/LIDConfigOperatorPolicy" }
}
override_resource {
  target = aws_iam_policy.logs_reader
  values = { arn = "arn:aws:iam::123456789012:policy/LIDLogsReaderPolicy" }
}
override_resource {
  target = aws_iam_role.operator
  values = { arn = "arn:aws:iam::123456789012:role/LIDOperatorRole", name = "LIDOperatorRole" }
}
override_resource {
  target = aws_iam_role.config_operator
  values = { arn = "arn:aws:iam::123456789012:role/LIDConfigOperatorRole", name = "LIDConfigOperatorRole" }
}
override_resource {
  target = aws_iam_role.logs_reader
  values = { arn = "arn:aws:iam::123456789012:role/LIDLogsReaderRole", name = "LIDLogsReaderRole" }
}
override_resource {
  target = aws_iam_policy.sandbox_api_user
  values = { arn = "arn:aws:iam::123456789012:policy/LIDSandboxApiUserPolicy" }
}
override_resource {
  target = aws_iam_policy.runner_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDRunnerBasePolicy" }
}
override_resource {
  target = aws_iam_policy.isolated_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDApiSandboxBasePolicy" }
}
override_resource {
  target = aws_iam_policy.agent_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDAgentBasePolicy" }
}
override_resource {
  target = aws_iam_policy.microvm_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDRunnerMicrovmBasePolicy" }
}
override_resource {
  target = aws_iam_policy.isolated_microvm_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDApiSandboxMicrovmBasePolicy" }
}
override_resource {
  target = aws_iam_policy.host_guest_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDHostGuestBasePolicy" }
}
override_resource {
  target = aws_iam_role.isolated_host_guest
  values = { arn = "arn:aws:iam::123456789012:role/LIDApiSandboxHostGuestRole", unique_id = "LIDApiSandboxHostGuestRole" }
}
override_resource {
  target = aws_iam_policy.isolated_host_guest_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDApiSandboxHostGuestBasePolicy" }
}
override_resource {
  target = aws_iam_role.agent_host_guest
  values = { arn = "arn:aws:iam::123456789012:role/LIDAgentHostGuestRole", unique_id = "LIDAgentHostGuestRole" }
}
override_resource {
  target = aws_iam_policy.agent_host_guest_base
  values = { arn = "arn:aws:iam::123456789012:policy/LIDAgentHostGuestBasePolicy" }
}
override_resource {
  target = aws_iam_policy.runner_roles
  values = { arn = "arn:aws:iam::123456789012:policy/LIDControllerRunnerRolesPolicy" }
}
override_resource {
  target = aws_iam_policy.kernel_microvm
  values = { arn = "arn:aws:iam::123456789012:policy/LIDControllerMicrovmPolicy" }
}
override_resource {
  target = aws_iam_role.sandbox_api
  values = { arn = "arn:aws:iam::123456789012:role/LIDSandboxApiFunctionRole" }
}
override_resource {
  target = aws_iam_role.webhooks
  values = { arn = "arn:aws:iam::123456789012:role/LIDWebhookFunctionRole" }
}
override_resource {
  target = aws_secretsmanager_secret.otel_headers
  values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:LIDOtelHeadersSecret" }
}
override_resource {
  target = aws_launch_template.linux
  values = { arn = "arn:aws:ec2:us-east-1:123456789012:launch-template/LIDLaunchTemplate" }
}
override_resource {
  target = aws_launch_template.windows
  values = { arn = "arn:aws:ec2:us-east-1:123456789012:launch-template/LIDWindowsLaunchTemplate" }
}
override_resource {
  target = aws_secretsmanager_secret.app
  values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:LIDAppSecret" }
}
override_resource {
  target = aws_lambda_function.sandbox_api
  values = { arn = "arn:aws:lambda:us-east-1:123456789012:function:LIDSandboxApiFunction" }
}
override_resource {
  target = aws_vpc.this
  values = { id = "LIDVpc", ipv6_cidr_block = "2600:1f18:1234:5600::/56" }
}
override_resource {
  target = aws_iam_role.teardown
  values = { arn = "arn:aws:iam::123456789012:role/LIDTeardownFunctionRole" }
}
override_resource {
  target = aws_iam_role.host
  values = { arn = "arn:aws:iam::123456789012:role/LIDHostRole", unique_id = "LIDHostRole" }
}
override_resource {
  target = aws_iam_role.host_guest
  values = { arn = "arn:aws:iam::123456789012:role/LIDHostGuestRole", unique_id = "LIDHostGuestRole" }
}
override_resource {
  target = aws_sqs_queue.host_events
  values = { arn = "arn:aws:sqs:us-east-1:123456789012:LIDHostEventsQueue" }
}
override_resource {
  target = aws_cloudwatch_event_rule.host_requests
  values = { arn = "arn:aws:events:us-east-1:123456789012:rule/LIDHostRequestsRule" }
}

# The template's conditions and parameters in internal/v4contract: every
# product, its own VPC with private subnets, its own App, and each optional
# permission.
variables {
  name             = "runs-on-v4-test"
  env              = "test"
  products         = ["github", "sandbox", "claude_code"]
  controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  github = {
    organization = "runs-on"
    waf          = true
  }
  network = {
    private = "true"
    # The network's resources need no IAM: this only plans them.
    firewall_policy_arn = "arn:aws:network-firewall:us-east-1:123456789012:firewall-policy/p"
  }
  runners = {
    pull_through_prefixes = ["docker-hub"]
  }
  efs = { file_system_id = "fs-0123456789abcdef0" }
  iam = {
    controller_policy_arns = ["arn:aws:iam::123456789012:policy/controller"]
    assignable_policy_arns = ["arn:aws:iam::123456789012:policy/deploy", "arn:aws:iam::aws:policy/AmazonBedrockLimitedAccess"]
  }
  monitoring = {
    budget_daily_usd = 50
  }
  alert_slack_webhook_url = "https://hooks.slack.com/services/T0/B0/x"
  otel = {
    endpoint = "https://otel.example.com"
  }
  otel_headers = "key=test"
  byoc         = true
}

run "iam_matches_the_template" {
  command = apply

  # roc finds each role by name in the CLI parameter (internal/v4contract
  # checks the template's the same way), and each role holds its own policy.
  assert {
    condition = jsondecode(aws_ssm_parameter.cli.value).roles == {
      operator           = "arn:aws:iam::123456789012:role/LIDOperatorRole"
      config             = "arn:aws:iam::123456789012:role/LIDConfigOperatorRole"
      logs               = "arn:aws:iam::123456789012:role/LIDLogsReaderRole"
      "logs-github"      = aws_iam_role.product_logs["github"].arn
      "logs-sandbox"     = aws_iam_role.product_logs["sandbox"].arn
      "logs-claude-code" = aws_iam_role.product_logs["claude-code"].arn
    } && jsondecode(aws_ssm_parameter.cli.value).resolver == aws_lambda_function.resolver.function_name
    error_message = "The CLI parameter must name each roc role under its --role name."
  }
  assert {
    condition = (
      aws_iam_role_policy_attachment.user_sandbox_api[0].role == aws_iam_role.user.name &&
      aws_iam_role_policy_attachment.user_sandbox_api[0].policy_arn == aws_iam_policy.sandbox_api_user[0].arn &&
      aws_iam_role_policy_attachment.config_operator.role == "LIDConfigOperatorRole" &&
      aws_iam_role_policy_attachment.logs_reader.role == "LIDLogsReaderRole" &&
      alltrue([for name, alias in aws_lambda_alias.product_logs :
        aws_iam_role_policy.product_logs[name].role == aws_iam_role.product_logs[name].id &&
        alias.function_name == aws_lambda_function.resolver.function_name &&
        alias.function_version == "$LATEST" && alias.name == "logs-${name}"
      ]) &&
      alltrue([for a in aws_iam_role_policy_attachment.operator : a.role == "LIDOperatorRole"])
    )
    error_message = "Each roc role's policy must be attached to that role."
  }

  assert {
    condition = (
      aws_budgets_budget.daily[0].name == "runs-on-v4-test-us-east-1-daily" &&
      anytrue([for f in aws_budgets_budget.daily[0].cost_filter : f.name == "Region" && one(f.values) == "us-east-1"]) &&
      anytrue([for f in aws_budgets_budget.daily[0].cost_filter : f.name == "TagKeyValue"])
    )
    error_message = "Daily budgets must be named and filtered by stack and region."
  }

  assert {
    condition = jsonencode({ for k, d in {
      instance                      = { managed = concat([for a in aws_iam_role_policy_attachment.instance : a.policy_arn], [aws_iam_role_policy_attachment.instance_base.policy_arn]), policies = aws_iam_role_policy.instance_scoped_cache[*].policy }
      runner_base                   = { managed = [], policies = [aws_iam_policy.runner_base.policy] }
      isolated_base                 = { managed = [], policies = [aws_iam_policy.isolated_base[0].policy] }
      agent_base                    = { managed = [], policies = [aws_iam_policy.agent_base[0].policy] }
      controller_runner_roles       = { managed = [], policies = [aws_iam_policy.runner_roles.policy] }
      controller_microvm            = { managed = [], policies = aws_iam_policy.kernel_microvm[*].policy }
      "instance/trust"              = { managed = [], policies = [aws_iam_role.instance.assume_role_policy] }
      isolated                      = { managed = concat(aws_iam_role_policy_attachment.isolated[*].policy_arn, aws_iam_role_policy_attachment.isolated_base[*].policy_arn), policies = [] }
      "isolated/trust"              = { managed = [], policies = [aws_iam_role.isolated[0].assume_role_policy] }
      agent                         = { managed = concat(aws_iam_role_policy_attachment.agent[*].policy_arn, aws_iam_role_policy_attachment.agent_base[*].policy_arn), policies = [] }
      "agent/trust"                 = { managed = [], policies = [aws_iam_role.agent[0].assume_role_policy] }
      microvm                       = { managed = aws_iam_role_policy_attachment.microvm_base[*].policy_arn, policies = [] }
      "microvm/trust"               = { managed = [], policies = [aws_iam_role.microvm[0].assume_role_policy] }
      microvm_base                  = { managed = [], policies = [aws_iam_policy.microvm_base[0].policy] }
      isolated_microvm              = { managed = aws_iam_role_policy_attachment.isolated_microvm_base[*].policy_arn, policies = [] }
      "isolated_microvm/trust"      = { managed = [], policies = [aws_iam_role.isolated_microvm[0].assume_role_policy] }
      isolated_microvm_base         = { managed = [], policies = [aws_iam_policy.isolated_microvm_base[0].policy] }
      microvm_build                 = { managed = [], policies = [aws_iam_role_policy.microvm_build[0].policy] }
      "microvm_build/trust"         = { managed = [], policies = [aws_iam_role.microvm_build[0].assume_role_policy] }
      kernel                        = { managed = concat([for a in aws_iam_role_policy_attachment.kernel : a.policy_arn], [aws_iam_role_policy_attachment.kernel_runner_roles.policy_arn], aws_iam_role_policy_attachment.kernel_microvm[*].policy_arn), policies = [aws_iam_role_policy.kernel.policy] }
      "kernel/trust"                = { managed = [], policies = [aws_iam_role.kernel.assume_role_policy] }
      controller_assume_host_guests = { managed = [], policies = aws_iam_role_policy.kernel_host_guests[*].policy }
      controller_execution          = { managed = [aws_iam_role_policy_attachment.controller_execution.policy_arn], policies = aws_iam_role_policy.controller_execution_otel[*].policy }
      "controller_execution/trust"  = { managed = [], policies = [aws_iam_role.controller_execution.assume_role_policy] }
      webhooks                      = { managed = aws_iam_role_policy_attachment.webhooks[*].policy_arn, policies = [aws_iam_role_policy.webhooks[0].policy] }
      "webhooks/trust"              = { managed = [], policies = [aws_iam_role.webhooks[0].assume_role_policy] }
      setup                         = { managed = [aws_iam_role_policy_attachment.setup.policy_arn], policies = [aws_iam_role_policy.setup.policy] }
      "setup/trust"                 = { managed = [], policies = [aws_iam_role.setup.assume_role_policy] }
      sandbox_api                   = { managed = aws_iam_role_policy_attachment.sandbox_api[*].policy_arn, policies = [aws_iam_role_policy.sandbox_api[0].policy] }
      "sandbox_api/trust"           = { managed = [], policies = [aws_iam_role.sandbox_api[0].assume_role_policy] }
      sandbox_api_user              = { managed = [], policies = [aws_iam_policy.sandbox_api_user[0].policy] }
      bucket_substrate              = { managed = [], policies = [aws_s3_bucket_policy.this["substrate"].policy] }
      bucket_cache                  = { managed = [], policies = [aws_s3_bucket_policy.this["cache"].policy] }
      queue_dead_letters            = { managed = [], policies = [aws_sqs_queue_policy.dead_letters.policy] }
      queue_agent_events            = { managed = [], policies = [aws_sqs_queue_policy.agent_events.policy] }
      queue_ec2_events              = { managed = [], policies = [aws_sqs_queue_policy.ec2_events.policy] }
      queue_webhooks                = { managed = [], policies = [aws_sqs_queue_policy.webhooks[0].policy] }
      queue_sandbox_requests        = { managed = [], policies = [aws_sqs_queue_policy.sandbox_requests[0].policy] }
      cache_broker                  = { managed = aws_iam_role_policy_attachment.cache_broker[*].policy_arn, policies = aws_iam_role_policy.cache_broker[*].policy }
      "cache_broker/trust"          = { managed = [], policies = [aws_iam_role.cache_broker.assume_role_policy] }
      cache_broker_assume           = { managed = [], policies = aws_iam_role_policy.cache_broker_assume[*].policy }
      user                          = { managed = [], policies = [aws_iam_role_policy.user.policy] }
      "user/trust"                  = { managed = [], policies = [aws_iam_role.user.assume_role_policy] }
      identity_broker               = { managed = [aws_iam_role_policy_attachment.identity_broker.policy_arn], policies = [aws_iam_role_policy.identity_broker.policy] }
      "identity_broker/trust"       = { managed = [], policies = [aws_iam_role.identity_broker.assume_role_policy] }
      identity_broker_assume        = { managed = [], policies = [aws_iam_role_policy.identity_broker_assume.policy] }
      topic_alarms                  = { managed = [], policies = aws_sns_topic_policy.alarms[*].policy }
      slack_alerts                  = { managed = aws_iam_role_policy_attachment.slack_alerts[*].policy_arn, policies = [] }
      "slack_alerts/trust"          = { managed = [], policies = [aws_iam_role.slack_alerts[0].assume_role_policy] }
      operator_policy               = { managed = [], policies = [aws_iam_policy.operator.policy] }
      operator                      = { managed = [for a in aws_iam_role_policy_attachment.operator : a.policy_arn], policies = [] }
      config_operator_policy        = { managed = [], policies = [aws_iam_policy.config_operator.policy] }
      config_operator               = { managed = [aws_iam_role_policy_attachment.config_operator.policy_arn], policies = [] }
      "config_operator/trust"       = { managed = [], policies = [aws_iam_role.config_operator.assume_role_policy] }
      logs_reader_policy            = { managed = [], policies = [aws_iam_policy.logs_reader.policy] }
      logs_reader                   = { managed = [aws_iam_role_policy_attachment.logs_reader.policy_arn], policies = [] }
      # OpenTofu cannot override a single for_each instance. Translate its
      # mock ARN to the template's logical ID here.
      github_logs_reader              = { managed = [], policies = [replace(aws_iam_role_policy.product_logs["github"].policy, aws_lambda_alias.product_logs["github"].arn, "LIDGitHubLogsAlias")] }
      "github_logs_reader/trust"      = { managed = [], policies = [aws_iam_role.product_logs["github"].assume_role_policy] }
      sandbox_logs_reader             = { managed = [], policies = [replace(aws_iam_role_policy.product_logs["sandbox"].policy, aws_lambda_alias.product_logs["sandbox"].arn, "LIDSandboxLogsAlias")] }
      "sandbox_logs_reader/trust"     = { managed = [], policies = [aws_iam_role.product_logs["sandbox"].assume_role_policy] }
      claude_code_logs_reader         = { managed = [], policies = [replace(aws_iam_role_policy.product_logs["claude-code"].policy, aws_lambda_alias.product_logs["claude-code"].arn, "LIDClaudeCodeLogsAlias")] }
      "claude_code_logs_reader/trust" = { managed = [], policies = [aws_iam_role.product_logs["claude-code"].assume_role_policy] }
      "logs_reader/trust"             = { managed = [], policies = [aws_iam_role.logs_reader.assume_role_policy] }
      interrupt                       = { managed = [], policies = [aws_iam_role_policy.interrupt.policy] }
      "interrupt/trust"               = { managed = [], policies = [aws_iam_role.interrupt.assume_role_policy] }
      "operator/trust"                = { managed = [], policies = [aws_iam_role.operator.assume_role_policy] }
      resolver                        = { managed = [aws_iam_role_policy_attachment.resolver.policy_arn], policies = [aws_iam_role_policy.resolver.policy] }
      table_state                     = { managed = [], policies = [aws_dynamodb_resource_policy.state.policy] }
      table_vault                     = { managed = [], policies = [aws_dynamodb_resource_policy.vault.policy] }
      teardown                        = { managed = [], policies = [aws_iam_role_policy.teardown.policy] }
      "teardown/trust"                = { managed = [], policies = [aws_iam_role.teardown.assume_role_policy] }
      "resolver/trust"                = { managed = [], policies = [aws_iam_role.resolver.assume_role_policy] }
      board                           = { managed = aws_iam_role_policy_attachment.board[*].policy_arn, policies = aws_iam_role_policy.board[*].policy }
      "board/trust"                   = { managed = [], policies = [aws_iam_role.board[0].assume_role_policy] }
      host                            = { managed = [], policies = [aws_iam_role_policy.host[0].policy] }
      "host/trust"                    = { managed = [], policies = [aws_iam_role.host[0].assume_role_policy] }
      host_guest                      = { managed = aws_iam_role_policy_attachment.host_guest_base[*].policy_arn, policies = [] }
      "host_guest/trust"              = { managed = [], policies = [aws_iam_role.host_guest[0].assume_role_policy] }
      host_guest_base                 = { managed = [], policies = [aws_iam_policy.host_guest_base[0].policy] }
      isolated_host_guest             = { managed = aws_iam_role_policy_attachment.isolated_host_guest_base[*].policy_arn, policies = [] }
      "isolated_host_guest/trust"     = { managed = [], policies = [aws_iam_role.isolated_host_guest[0].assume_role_policy] }
      isolated_host_guest_base        = { managed = [], policies = [aws_iam_policy.isolated_host_guest_base[0].policy] }
      agent_host_guest                = { managed = aws_iam_role_policy_attachment.agent_host_guest_base[*].policy_arn, policies = [] }
      "agent_host_guest/trust"        = { managed = [], policies = [aws_iam_role.agent_host_guest[0].assume_role_policy] }
      agent_host_guest_base           = { managed = [], policies = [aws_iam_policy.agent_host_guest_base[0].policy] }
      queue_host_events               = { managed = [], policies = [aws_sqs_queue_policy.host_events[0].policy] }
      } : k => {
      managed = sort([for m in d.managed : replace(m, "/(arn:aws:[^ ]*?)?LID([A-Za-z0-9]+)/", "<$2>")])
      statements = sort(flatten([for p in d.policies : [for s in jsondecode(p).Statement : jsonencode({
        a  = sort(flatten([try(s.Action, [])]))
        c  = sort(flatten([for op, kv in try(s.Condition, {}) : [for key, v in kv : "${op}:${key}=${join("|", sort([for x in flatten([v]) : replace(tostring(x), "/(arn:aws:[^ ]*?)?LID([A-Za-z0-9]+)/", "<$2>")]))}"]]))
        e  = s.Effect
        na = sort(flatten([try(s.NotAction, [])]))
        nr = sort([for x in flatten([try(s.NotResource, [])]) : replace(x, "/(arn:aws:[^ ]*?)?LID([A-Za-z0-9]+)/", "<$2>")])
        p  = try(sort(flatten([for t, v in s.Principal : [for x in flatten([v]) : "${t}:${replace(x, "/(arn:aws:[^ ]*?)?LID([A-Za-z0-9]+)/", "<$2>")}"]])), [for x in flatten([try(s.Principal, [])]) : tostring(x)])
        r  = sort([for x in flatten([try(s.Resource, [])]) : replace(x, "/(arn:aws:[^ ]*?)?LID([A-Za-z0-9]+)/", "<$2>")])
      })]]))
    } }) == jsonencode(jsondecode(file("${path.module}/tests/iam.json")))
    error_message = "The module's IAM differs from the template's (tests/iam.json): grant both the same."
  }
}

# The own VPC spans three zones by default, and the first two zones'
# subnets stay where a two-zone VPC had them, so an upgrade only adds the
# third's. A region with two zones gets two.
run "own_vpc_spans_three_zones" {
  command = plan

  assert {
    condition = jsonencode([for s in concat(aws_subnet.public, aws_subnet.private, aws_subnet.firewall) : "${s.availability_zone} ${s.cidr_block}"]) == jsonencode([
      "us-east-1a 10.1.0.0/20", "us-east-1b 10.1.16.0/20", "us-east-1c 10.1.32.0/20",
      "us-east-1a 10.1.128.0/20", "us-east-1b 10.1.144.0/20", "us-east-1c 10.1.160.0/20",
      "us-east-1a 10.1.224.0/20", "us-east-1b 10.1.240.0/20", "us-east-1c 10.1.208.0/20",
    ])
    error_message = "The own VPC's subnets moved: a stack made with fewer zones would have them replaced."
  }
  assert {
    condition     = length(aws_route.public) == 3 && length(aws_route.edge) == 3 && length(aws_nat_gateway.this) == 1
    error_message = "Each zone needs its default and edge routes, and the private subnets share one NAT gateway (one static egress IP)."
  }
}

run "two_zones" {
  command = plan
  variables {
    network = {
      private                 = "true"
      firewall_policy_arn     = "arn:aws:network-firewall:us-east-1:123456789012:firewall-policy/p"
      availability_zone_count = 2
    }
  }
  assert {
    condition     = length(aws_subnet.public) == 2 && length(aws_subnet.private) == 2 && length(aws_subnet.firewall) == 2
    error_message = "network.availability_zone_count = 2 makes two zones' subnets."
  }
}

run "region_with_two_zones" {
  command = plan
  variables {
    network = {
      private             = "true"
      firewall_policy_arn = ""
    }
  }
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-west-1a", "us-west-1c"] }
  }
  assert {
    condition     = jsonencode(aws_subnet.public[*].availability_zone) == jsonencode(["us-west-1a", "us-west-1c"])
    error_message = "By default a region with two zones gets two."
  }
}

run "three_zones_asked_in_a_two_zone_region" {
  command = plan
  variables {
    network = {
      private                 = "true"
      firewall_policy_arn     = ""
      availability_zone_count = 3
    }
  }
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-west-1a", "us-west-1c"] }
  }
  expect_failures = [data.aws_availability_zones.available]
}

run "agents_without_sandbox" {
  command = apply
  variables {
    products = ["github", "claude_code"]
  }
  assert {
    condition     = length(aws_iam_role.agent) == 1 && length(aws_iam_instance_profile.agent) == 1
    error_message = "The agents' sessions need their role and its profile without the sandbox product."
  }
  assert {
    condition     = length(aws_iam_role.isolated) == 0 && length(aws_cloudwatch_log_group.api_sandboxes) == 0
    error_message = "The sandbox API's sandboxes' role and log group must not be created without the sandbox product."
  }
  assert {
    condition     = length(aws_lambda_function.sandbox_api) == 0
    error_message = "The sandbox API must not be created without the sandbox product."
  }
}

run "claude_code_only_omits_microvm" {
  command = apply
  variables {
    products = ["claude_code"]
    github   = {}
  }
  assert {
    condition = (
      keys(aws_iam_role.product_logs) == ["claude-code"] &&
      keys(aws_lambda_alias.product_logs) == ["claude-code"] &&
      jsondecode(aws_ssm_parameter.cli.value).roles["logs-claude-code"] == aws_iam_role.product_logs["claude-code"].arn
    )
    error_message = "Create and advertise log readers only for enabled products."
  }
  assert {
    condition     = length(aws_iam_role.microvm) == 0 && length(aws_iam_role.isolated_microvm) == 0 && length(aws_iam_role.microvm_build) == 0
    error_message = "MicroVM IAM roles must not be created when neither github nor sandbox is in products."
  }
  assert {
    condition     = length(aws_cloudwatch_log_group.microvms) == 0 && length(aws_cloudwatch_log_group.microvm_images) == 0
    error_message = "MicroVM log groups must not be created when neither github nor sandbox is in products."
  }
  assert {
    condition     = output.microvm_image_build_role_arn == null
    error_message = "microvm_image_build_role_arn output must be null when neither github nor sandbox is in products."
  }
  assert {
    condition     = length(aws_iam_policy.kernel_microvm) == 0 && length(aws_iam_role_policy_attachment.kernel_microvm) == 0 && !strcontains(aws_iam_role_policy.kernel.policy, "RunMicrovm")
    error_message = "The controller's MicroVM policy must not be created or attached when neither github nor sandbox is in products."
  }
  assert {
    condition     = output.secrets.claude_code_environment_key_prefix == "/runs-on/runs-on-v4-test/secrets/claude_code/" && !contains(keys(output.secrets), "github_enterprise_pat")
    error_message = "secrets output must expose claude_code prefix and omit GitHub secrets when github is disabled."
  }
  assert {
    condition     = output.secrets.claude_code_environment_key_prefix == "/runs-on/runs-on-v4-test/secrets/claude_code/" && !contains(keys(output.secrets), "github_enterprise_pat")
    error_message = "secrets output must expose claude_code prefix and omit GitHub secrets when github is disabled."
  }
}

run "github_webhook_disabled" {
  command = apply
  variables {
    products = ["github"]
    github = {
      organization = "runs-on"
      webhook      = false
      waf          = false
    }
  }
  assert {
    condition     = length(aws_lambda_function.webhooks) == 0 && length(aws_sqs_queue.webhooks) == 0 && length(aws_api_gateway_rest_api.webhooks) == 0 && output.webhook_url == null
    error_message = "Public webhook ingress and queue must be omitted when github.webhook is false."
  }
}

run "enterprise_only_omits_app_and_webhook" {
  command = apply
  variables {
    products = ["github"]
    github = {
      enterprise = "acme-corp"
      url        = "https://acme.ghe.com"
    }
  }
  assert {
    condition     = length(aws_secretsmanager_secret.app) == 0 && output.github_app_setup_url == null && output.github_app_secret_arn == ""
    error_message = "Enterprise-only stacks without organization or app_secret_arn must not create a GitHub App secret or setup URL."
  }
  assert {
    condition     = length(aws_lambda_function.webhooks) == 0 && length(aws_sqs_queue.webhooks) == 0 && output.webhook_url == null
    error_message = "Enterprise-only stacks must default github.webhook to false (no public webhook URL or queue)."
  }
  assert {
    condition     = output.secrets.license == "/runs-on/runs-on-v4-test/secrets/keys/license" && output.secrets.github_enterprise_pat == "/runs-on/runs-on-v4-test/secrets/github/enterprise-pat"
    error_message = "Enterprise stacks must surface license and github_enterprise_pat in output.secrets."
  }
  assert {
    condition     = length(aws_lambda_function.sandbox_api) == 0 && output.sandbox_api_url == null
    error_message = "Sandbox API must not be created when products is [\"github\"]."
  }
}

run "hybrid_org_and_enterprise" {
  command = plan
  variables {
    products = ["github"]
    github = {
      organization = "acme-platform"
      enterprise   = "acme-corp"
    }
  }
  assert {
    condition     = length(aws_secretsmanager_secret.app) == 1 && length(aws_lambda_function.webhooks) == 1
    error_message = "Hybrid org + enterprise stacks must create the GitHub App secret and webhook by default."
  }
  assert {
    condition     = output.secrets.github_enterprise_pat == "/runs-on/runs-on-v4-test/secrets/github/enterprise-pat"
    error_message = "Hybrid org + enterprise stacks must include github_enterprise_pat in output.secrets."
  }
}

run "github_requires_org_enterprise_or_app" {
  command = plan
  variables {
    products = ["github"]
    github   = {}
  }
  expect_failures = [terraform_data.github_check]
}

run "config_ownership_metadata" {
  command = plan
  variables {
    products = ["github"]
    github = {
      organization = "runs-on"
    }
    config = { content = "github:\n  flex:\n    allow:\n      ec2: [\"*\"]\n" }
  }
  assert {
    condition     = length(aws_s3_object.config) == 1
    error_message = "aws_s3_object.config must be created when var.config is set."
  }
  assert {
    condition     = aws_s3_object.config[0].etag == md5(var.config.content)
    error_message = "aws_s3_object.config must set etag = md5(var.config.content) so out-of-band edits show up as drift."
  }
  assert {
    condition     = aws_s3_object.config[0].metadata["managed-by"] == "terraform"
    error_message = "aws_s3_object.config must carry metadata managed-by = terraform for roc stack config apply."
  }
}

run "config_empty_unmanaged" {
  command = plan
  variables {
    products = ["github"]
    github = {
      organization = "runs-on"
    }
    config = null
  }
  assert {
    condition     = length(aws_s3_object.config) == 0
    error_message = "aws_s3_object.config must not be created when var.config is null so roc stack config apply owns it without drift."
  }
}

run "byoc_disabled_cleanup" {
  command = apply
  variables {
    byoc = false
  }
  assert {
    condition = alltrue([for action in ["sqs:ListQueues", "sqs:DeleteQueue", "rolesanywhere:DeleteTrustAnchor", "rolesanywhere:DeleteCrl"] :
      strcontains(aws_iam_role_policy.kernel.policy, action)
    ])
    error_message = "The controller must retain host cleanup permissions with BYOC disabled."
  }
}
