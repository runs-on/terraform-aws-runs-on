# Input variables for the RunsOn Flex control plane module

variable "region" {
  description = "AWS region"
  type        = string
}

variable "account_id" {
  description = "AWS account ID"
  type        = string
}

variable "stack_name" {
  description = "Stack name for resource naming"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "cost_allocation_tag" {
  description = "Tag key for cost allocation"
  type        = string
}

variable "license_key" {
  description = "RunsOn license key"
  type        = string
  sensitive   = true
}

variable "network" {
  description = "Shared runner networking resources"
  type = object({
    vpc_id             = string
    private_mode       = string
    public_subnet_ids  = list(string)
    private_subnet_ids = list(string)
    security_group_ids = list(string)
  })
}

variable "extras" {
  description = "Shared runner extras resources"
  type = object({
    cache = object({
      bucket_id   = string
      bucket_name = string
      bucket_arn  = string
    })
    efs = object({
      enabled           = bool
      file_system_id    = string
      file_system_arn   = string
      file_system_dns   = string
      security_group_id = string
    })
    ecr = object({
      enabled         = bool
      repository_arn  = string
      repository_name = string
      repository_url  = string
    })
    pull_through_cache = object({
      enabled           = bool
      registry_url      = string
      docker_hub_prefix = string
      rules = map(object({
        ecr_repository_prefix      = string
        upstream_registry_url      = string
        upstream_repository_prefix = string
      }))
    })
  })
}

variable "compute" {
  description = "Shared runner compute resources"
  type = object({
    runner_iam = object({
      role_arn     = string
      role_name    = string
      role_id      = string
      profile_arn  = string
      profile_name = string
    })
    runner_logs = object({
      group_name          = string
      group_arn           = string
      resource_group_name = string
      resource_group_arn  = string
    })
    launch_templates = object({
      linux_default = object({
        id             = string
        latest_version = number
      })
      linux_default_nested = object({
        id             = string
        latest_version = number
      })
      windows_default = object({
        id             = string
        latest_version = number
      })
      windows_default_nested = object({
        id             = string
        latest_version = number
      })
      linux_private = object({
        id             = string
        latest_version = number
      })
      linux_private_nested = object({
        id             = string
        latest_version = number
      })
      windows_private = object({
        id             = string
        latest_version = number
      })
      windows_private_nested = object({
        id             = string
        latest_version = number
      })
    })
  })
}

variable "github" {
  description = "GitHub settings and optional declarative app secret payload"
  type = object({
    organization   = string
    enterprise_url = string
    api_strategy   = string
    apps           = any
  })
}

variable "runtime" {
  description = "Flex runtime settings"
  type = object({
    image                     = string
    tag                       = string
    maintenance_mode          = bool
    size                      = string
    capacity_provider         = string
    force_new_deployment      = bool
    private_mode              = string
    subnet_ids                = optional(list(string), [])
    security_group_ids        = optional(list(string), [])
    ecr_repository_url        = string
    custom_policy_arns        = list(string)
    otel_exporter_endpoint    = string
    otel_exporter_headers     = string
    otel_exporter_temporality = string
    otel_resource_attributes  = optional(string, "")
    otel_logs_enabled         = bool
    otel_traces_enabled       = bool
    logger_level              = string
    extra_env_vars            = map(string)
    container_insights        = optional(bool, false)
  })
}

variable "runner" {
  description = "Flex EC2 runner settings published into stack config"
  type = object({
    ssh_allowed                     = bool
    ebs_encryption_key_id           = string
    max_runtime                     = number
    config_auto_extends_from        = string
    repo_config_default_branch_only = optional(bool, false)
    ami_label_allowed               = optional(bool, false)
    ami_label_owners                = optional(list(string), ["self", "135269210855"])
    custom_tags                     = list(string)
  })
}

variable "operations" {
  description = "Flex operational controls and integrations"
  type = object({
    app_budget_daily_usd              = number
    enable_default_dashboard          = optional(bool, true)
    enable_cost_reports               = optional(string, "daily")
    spot_circuit_breaker              = string
    enable_warm_pools                 = optional(bool, true)
    integration_step_security_api_key = string
    enable_admin_routes               = bool
    enable_waf                        = bool
    public_ingress_web_acl_arn        = string
    # Opt-in: runner extras (e.g. s3-cache, otel) that are always enabled for
    # every runner, regardless of label or repo config overrides.
    mandatory_extras = optional(list(string), [])
    # CloudWatch Logs retention for control-plane and Lambda log groups.
    # Values below 14 keep 14 days.
    log_retention_days                         = optional(number, 14)
    locks_table_point_in_time_recovery_enabled = optional(bool, false)
  })

  validation {
    condition     = contains(["no", "daily", "weekly", "monthly"], var.operations.enable_cost_reports)
    error_message = "operations.enable_cost_reports must be one of: no, daily, weekly, monthly."
  }
}

variable "alerts" {
  description = "Flex alert delivery settings"
  type = object({
    email             = string
    slack_webhook_url = string
  })

  validation {
    condition     = trimspace(var.alerts.email) != ""
    error_message = "alerts.email must not be empty."
  }
}

variable "messaging_kms_key_arn" {
  description = "Customer-managed KMS key ARN for SQS queue and SNS alert topic encryption. Empty keeps SQS-managed SSE on queues and no SSE on the topic (SNS default disk encryption only)."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Additional tags for all resources"
  type        = map(string)
}

variable "enable_cache_isolation" {
  description = "Vend brokered, per-repository credentials for Magic Cache data under scoped-cache/*. The always-created broker stays idle when false; direct cache/* access is stack-shared in both modes"
  type        = bool
  default     = true
}

variable "permission_boundary_arn" {
  description = "Optional IAM permissions boundary ARN applied to control plane roles"
  type        = string
  default     = ""
}

variable "diagnostic_settings" {
  description = "Non-sensitive stack settings exposed by the job diagnostics resolver"
  type        = any
  default     = {}
}
