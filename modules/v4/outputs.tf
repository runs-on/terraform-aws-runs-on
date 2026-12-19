output "dashboard_url" {
  value = var.monitoring.cloudwatch_dashboard ? "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${local.name}-${local.region}" : null
}

output "bucket_name" {
  value = aws_s3_bucket.substrate.id
}

output "cache_bucket_name" {
  value = aws_s3_bucket.cache.id
}

output "security_group_id" {
  description = "The CI sandboxes' default security group, unless a fleet's egress.security_groups replace it: let your endpoints or services accept it"
  value       = aws_security_group.sandboxes.id
}

output "isolated_security_group_id" {
  description = "The sandbox API's sandboxes' and Claude Code sessions' default security group, unless a fleet's egress.security_groups replace it"
  value       = local.isolated ? aws_security_group.isolated[0].id : null
}

output "controller_security_group_id" {
  value = aws_security_group.controller.id
}

output "efs_file_system_id" {
  description = "efs's file system once its policy is set, null without efs: make its mount targets with it, so that they come after the policy and go before it, and a configuration that drops efs but keeps them fails to plan"
  value       = one(aws_efs_file_system_policy.this[*].file_system_id)
}

output "vpc_id" {
  value = local.vpc_id
}

output "public_subnet_ids" {
  value = local.public_subnet_ids
}

output "private_subnet_ids" {
  value = local.private_subnet_ids
}

output "github_app_secret_arn" {
  value = local.app_secret_arn
}

output "github_app_setup_url" {
  description = "Open it to create the stack's GitHub App, then install the App"
  value       = local.make_app ? aws_lambda_function_url.setup[0].function_url : null
}

output "status_page_url" {
  description = "The stack's status page, public and without secrets: health checks, a first job, where to look (null with status_page = false)"
  value       = var.controller.status_page ? aws_lambda_function_url.setup[0].function_url : null
}

output "webhook_url" {
  description = "The GitHub App's webhook URL"
  value       = local.github_webhook ? local.webhook_url : null
}

output "sandbox_api_url" {
  description = "The sandbox API, /v1/sandboxes (AWS SigV4, service lambda)"
  value       = local.sandbox ? aws_lambda_function_url.sandbox_api[0].function_url : null
}

output "sandbox_api_user_policy_arn" {
  description = "The permissions of the people and CI roles that use API sandboxes (roc sandbox), for permission sets, IAM users and roles; each caller owns its own sandboxes"
  value       = local.sandbox ? aws_iam_policy.sandbox_api_user[0].arn : null
}

output "runner_role_name" {
  description = "The name of runner_role_arn, to attach policies to it outside the stack"
  value       = aws_iam_role.instance.name
}

output "runner_role_arn" {
  description = "The default role of CI jobs (EC2) whose flex section or fleet names no policies: name it in your own policies to let jobs in. Policies named in the config (from assignable_policy_arns) get roles of their own. Credentials copied off a sandbox keep working elsewhere until they expire"
  value       = aws_iam_role.instance.arn
}

output "api_sandbox_role_name" {
  description = "The name of api_sandbox_role_arn, to attach policies to it outside the stack"
  value       = local.sandbox ? aws_iam_role.isolated[0].name : null
}

output "api_sandbox_role_arn" {
  description = "The default role of the sandbox API's sandboxes (EC2) without custom policies"
  value       = local.sandbox ? aws_iam_role.isolated[0].arn : null
}

output "agent_role_name" {
  description = "The name of agent_role_arn, to attach policies to it outside the stack"
  value       = local.agents ? aws_iam_role.agent[0].name : null
}

output "agent_role_arn" {
  description = "The default role of the agents' sessions (EC2) without custom policies"
  value       = local.agents ? aws_iam_role.agent[0].arn : null
}

output "operator_policy_arn" {
  description = "Operator permissions for IAM users and permission sets. For sandbox API administration across owners, products or images, assume the stack's operator role with roc --role operator."
  value       = aws_iam_policy.operator.arn
}

output "operator_role_arn" {
  description = "roc's operator role (roc --role operator)"
  value       = aws_iam_role.operator.arn
}

output "config_operator_policy_arn" {
  description = "roc stack config's permissions and no other, for the role a CI job reads or applies the stack's config with (roc stack config --no-assume-role)"
  value       = aws_iam_policy.config_operator.arn
}

output "config_operator_role_arn" {
  description = "roc's role for the stack's config only (roc --role config)"
  value       = aws_iam_role.config_operator.arn
}

output "logs_reader_policy_arn" {
  description = "roc logs' permissions and no other (the logs of every job, sandbox and session, and the stack's), for IAM users and permission sets that only read logs (roc logs runs on your own credentials unless --role says otherwise)"
  value       = aws_iam_policy.logs_reader.arn
}

output "logs_reader_role_arn" {
  description = "roc's role for logs only (roc --role logs)"
  value       = aws_iam_role.logs_reader.arn
}

output "github_logs_reader_role_arn" {
  description = "Read the workload logs of GitHub jobs only (roc --role logs-github)"
  value       = local.github ? aws_iam_role.product_logs["github"].arn : null
}

output "sandbox_logs_reader_role_arn" {
  description = "Read the workload logs of API sandboxes only (roc --role logs-sandbox)"
  value       = local.sandbox ? aws_iam_role.product_logs["sandbox"].arn : null
}

output "claude_code_logs_reader_role_arn" {
  description = "Read the workload logs of Claude Code sessions only (roc --role logs-claude-code)"
  value       = local.claude_code ? aws_iam_role.product_logs["claude-code"].arn : null
}

output "microvm_image_build_role_arn" {
  description = "The role runs-ond builds the stack's Lambda MicroVM images with"
  value       = local.microvm ? aws_iam_role.microvm_build[0].arn : null
}

output "secrets" {
  description = "SSM Parameter Store SecureString paths watched by the controller (manage with `roc stack secrets set` or `aws ssm put-parameter`; never stored in Terraform state)"
  value = merge(
    {
      license = "/runs-on/${local.name}/secrets/keys/license"
    },
    local.github ? {
      github_stepsecurity_api_key = "/runs-on/${local.name}/secrets/github/stepsecurity-api-key"
    } : {},
    local.github && var.github.enterprise != "" ? {
      github_enterprise_pat = "/runs-on/${local.name}/secrets/github/enterprise-pat"
    } : {},
    local.claude_code ? {
      claude_code_environment_key_prefix = "/runs-on/${local.name}/secrets/claude_code/"
    } : {},
  )
}
