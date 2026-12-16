# The stack's parameters (deploy/v4/stack.yaml), grouped into idiomatic
# Terraform blocks, plus what the module adds for your own network and IAM.

variable "name" {
  description = "The stack's name (the stack name of a CloudFormation install): it names every resource and tags what runs-ond launches"
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,39}$", var.name))
    error_message = "name: lowercase letters, digits and dashes, up to 40 characters, starting with a letter (bucket names hold it)."
  }
}

variable "env" {
  description = "The env= label of the jobs the stack runs (production, as in v3, also takes jobs without one) and its fleets' env"
  type        = string
  default     = "production"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]{1,40}$", var.env))
    error_message = "env: letters, digits, '_', '.' and '-'."
  }
}

variable "products" {
  description = "What the stack serves: github (GitHub Actions jobs: flex from webhooks or polling, shaped by their labels, and fleets with warm pools), sandbox (sandboxes asked for through the stack's API), claude_code (Claude Code self-hosted environments). Each corresponds to a top-level section in config/stack.yml; Lambda MicroVM roles are created automatically when github or sandbox is enabled, with zero runtime Lambda calls until a lambda runner is used"
  type        = list(string)
  default     = ["github"]
  validation {
    condition     = length(var.products) > 0 && alltrue([for p in var.products : contains(["github", "sandbox", "claude_code"], p)])
    error_message = "products: one or more of github, sandbox, claude_code."
  }
}

variable "controller_image" {
  description = "The runs-ond image (with its agents) the stack runs as an ECS service, by digest. On a released version of runs-on/terraform-aws-runs-on (?ref=v4.X.Y), this defaults to the release's image and only needs to be set to override it"
  type        = string
  default     = "public.ecr.aws/c5h5o9k1/runs-on/runs-on@sha256:4d3d3753e6ba14e57e9507edbcc12b78d8ceb91173d86cd68f11206c54a20ab4"
}

variable "config" {
  description = "The stack's config ({ content = file(\"stack.yml\") }; null leaves it to `roc stack config apply`). content is YAML or JSON (a file, or yamlencode() or jsonencode() of an object, which may name resources of the same plan, such as a security group): its github, sandbox and claude_code sections, and the runners and images their fleets and jobs may name besides the built-in ones. Written to config/stack.yml in the stack's bucket (and in Terraform state: keep secrets out of it; the license key and other secrets are SecureString parameters under /runs-on/<stack>/secrets/, managed with `roc stack secrets`). Terraform then owns it: `roc stack config apply` refuses to change it without --force, and the next apply puts the module's back. The controller restarts on a valid change within a minute and keeps running on the previous config if a new one is refused (`roc stack config check` validates first). When null, `roc stack config apply` manages it. Clearing this input deletes the object until the controller restores the last accepted config on its next poll or start. To keep the exact object, remove aws_s3_object.config[0] from Terraform state before clearing the input and use --force on the first roc change. A first start without an accepted config seeds a default"
  type = object({
    content = string
  })
  default = null
  validation {
    condition     = var.config == null || can(keys(yamldecode(var.config.content)))
    error_message = "config.content: a YAML or JSON object (file(\"stack.yml\"), or jsonencode() of an object)."
  }
}

variable "byoc" {
  description = "BYOC enrolled hosts (docs/v4/BYOC.md): machines you own run the sandboxes of runners with backend: byoc/<group>. Adds a KMS key ($1 a month), the hosts' roles, a Roles Anywhere profile and the hosts' events queue, and turns the stack's CloudWatch alarms and metrics on"
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags on every resource the module makes (runs-ond adds the stack tag to what it launches)"
  type        = map(string)
  default     = {}
}

# --- GitHub

variable "github" {
  description = <<-EOT
    GitHub integration settings (used when "github" is in products):
    - organization: GitHub organization login. When set and app_secret_arn is empty, the module creates a GitHub App through its setup page (github_app_setup_url) and uses it as the default scope for github.flex and github.fleets.
    - enterprise: GitHub Enterprise slug for enterprise-level runner scale sets (github.fleets). When set without organization or app_secret_arn, no GitHub App secret or public webhook is created and fleets default to this enterprise (authenticating via SSM /runs-on/<stack>/secrets/github/enterprise-pat until GitHub supports Enterprise GitHub Apps for runners).
    - url: GitHub web URL (https://github.com, a GHE.com tenant https://<name>.ghe.com, or GitHub Enterprise Server).
    - app_secret_arn: Existing Secrets Manager secret holding the GitHub App (v3's format works; note that v3 Apps need Organization permissions > Self-hosted runners: Read and write added for org fleets, and sharing an App with a live v3 stack competes over the webhook URL).
    - webhook: Public webhook endpoint for workflow_job events. Null (default) enables it when the stack uses a GitHub App and disables it for enterprise-only stacks. Setting false skips the public Lambda URL, API Gateway and WAF: github.flex runs via the polling reconciler (~2-3 min pickup) and github.fleets scale sets are unaffected.
    - waf: Put GitHub webhooks behind a regional API Gateway and AWS WAFv2 web ACL admitting only github.com webhook IPs (github.com only).
  EOT
  type = object({
    organization   = optional(string, "")
    enterprise     = optional(string, "")
    url            = optional(string, "https://github.com")
    app_secret_arn = optional(string, "")
    webhook        = optional(bool, null)
    waf            = optional(bool, false)
  })
  default = {}
  validation {
    condition     = can(regex("^[A-Za-z0-9-]*$", var.github.organization))
    error_message = "github.organization: an organization login."
  }
  validation {
    condition     = can(regex("^[A-Za-z0-9-]*$", var.github.enterprise))
    error_message = "github.enterprise: an enterprise slug."
  }
  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.github.url))
    error_message = "github.url: https://host, without a path."
  }
  validation {
    condition     = can(regex("^(arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+)?$", var.github.app_secret_arn))
    error_message = "github.app_secret_arn: a Secrets Manager secret ARN, or empty."
  }
}

# --- Network

variable "network" {
  description = <<-EOT
    VPC, subnet, firewall and security group settings:
    - vpc_id: Existing VPC ID (with public_subnet_ids); empty makes the module's own VPC.
    - public_subnet_ids: Public subnets of vpc_id (IGW route, public IPs); empty with the module's own VPC.
    - private_subnet_ids: Private subnets of vpc_id (NAT route) for private=true/always/only jobs (optional).
    - vpc_cidr_block: IPv4 CIDR (/16 to /20) for the module's own VPC; changing it replaces the VPC.
    - availability_zone_count: Zones for the module's own VPC (2 or 3, or null for up to 3: 3, or 2 in us-west-1).
    - private: "false", "true" (opt-in private=true jobs), "always" (all jobs unless private=false), or "only" (all jobs and the controller).
    - ipv6_enabled: Assign IPv6 addresses to sandboxes (must stay false with firewall_policy_arn).
    - firewall_policy_arn: AWS Network Firewall policy ARN to filter IPv4 egress of the module's own VPC.
    - controller_subnet_ids: Subnets with a NAT route for the controller task (no public IP); empty uses public_subnet_ids (or private_subnet_ids when private = "only").
    - controller_security_group_ids: Extra security groups attached to the controller task.
  EOT
  type = object({
    vpc_id                        = optional(string, "")
    public_subnet_ids             = optional(list(string), [])
    private_subnet_ids            = optional(list(string), [])
    vpc_cidr_block                = optional(string, "10.1.0.0/16")
    availability_zone_count       = optional(number, null)
    private                       = optional(string, "false")
    ipv6_enabled                  = optional(bool, false)
    firewall_policy_arn           = optional(string, "")
    controller_subnet_ids         = optional(list(string), [])
    controller_security_group_ids = optional(list(string), [])
  })
  default = {}
  validation {
    condition     = can(cidrhost(var.network.vpc_cidr_block, 0)) && tonumber(split("/", var.network.vpc_cidr_block)[1]) >= 16 && tonumber(split("/", var.network.vpc_cidr_block)[1]) <= 20
    error_message = "network.vpc_cidr_block: an IPv4 range from /16 to /20."
  }
  validation {
    condition     = contains([2, 3], coalesce(var.network.availability_zone_count, 3))
    error_message = "network.availability_zone_count: 2 or 3, or null for up to three of the region's zones."
  }
  validation {
    condition     = contains(["false", "true", "always", "only"], var.network.private)
    error_message = "network.private: false, true, always or only."
  }
  validation {
    condition     = can(regex("^(arn:aws[a-z-]*:network-firewall:[a-z0-9-]+:[0-9]{12}:firewall-policy/.+)?$", var.network.firewall_policy_arn))
    error_message = "network.firewall_policy_arn: an AWS Network Firewall policy ARN, or empty."
  }
}

# --- IAM

variable "iam" {
  description = <<-EOT
    IAM boundaries, path, and assignable workload policies:
    - assignable_policy_arns: Managed IAM policy ARNs (no wildcards) that config/stack.yml policies: may attach to runners and fleets across ec2, lambda and byoc/*.
    - controller_policy_arns: Managed IAM policies attached directly to the controller's task role (v3's AppCustomPolicy).
    - path: IAM path for the module's roles, instance profiles and policies. Default: /runs-on/<name>/.
    - permissions_boundary: Permissions boundary ARN applied to the module's IAM roles (and roles created by the controller).
  EOT
  type = object({
    assignable_policy_arns = optional(list(string), [])
    controller_policy_arns = optional(list(string), [])
    path                   = optional(string, null)
    permissions_boundary   = optional(string, null)
  })
  default = {}
  validation {
    condition     = alltrue([for a in var.iam.assignable_policy_arns : can(regex("^arn:aws[a-z-]*:iam::(aws|[0-9]{12}):policy/[^*?]+$", a))])
    error_message = "iam.assignable_policy_arns: managed IAM policy ARNs, without wildcards (the controller's attach condition would take one as a pattern)."
  }
}

# --- Runners, cache and storage

variable "runners" {
  description = <<-EOT
    Default runner, cache and ECR pull-through settings:
    - root_volume_gib: Linux sandboxes' default root volume size in GiB (default 40).
    - encrypt_ebs: Encrypt root EBS volumes with the account's EBS key (sticky disks are always encrypted).
    - spot_circuit_breaker: Spot off for RECOVERY minutes after TRIP interruptions within WINDOW minutes (TRIP/WINDOW/RECOVERY), or "false".
    - unassigned_ceiling: sandboxd powers off after this duration without an assignment (default "1h").
    - mandatory_extras: Extras enabled on every Linux runner regardless of labels (e.g. ["s3-cache"]).
    - custom_tags: Extra tags on every sandbox instance and volume (at most 20, keys cannot start with "runs-on").
    - cost_allocation_tag: Tag key set to the stack's name on every sandbox instance and volume (default "stack"; empty adds none).
    - cache_expiration_in_days: Days the cache bucket and ECR cache retain entries (default 10).
    - pull_through_prefixes: Account ECR pull-through cache repository prefixes reachable by extras=ecr-pull-through.
    - docker_hub_prefix: One of pull_through_prefixes mirroring registry-1.docker.io without an upstream prefix.
  EOT
  type = object({
    root_volume_gib          = optional(number, 40)
    encrypt_ebs              = optional(bool, false)
    spot_circuit_breaker     = optional(string, "2/15/30")
    unassigned_ceiling       = optional(string, "1h")
    mandatory_extras         = optional(list(string), [])
    custom_tags              = optional(map(string), {})
    cost_allocation_tag      = optional(string, "stack")
    cache_expiration_in_days = optional(number, 10)
    pull_through_prefixes    = optional(list(string), [])
    docker_hub_prefix        = optional(string, "")
  })
  default = {}
  validation {
    condition     = var.runners.root_volume_gib >= 1 && floor(var.runners.root_volume_gib) == var.runners.root_volume_gib
    error_message = "runners.root_volume_gib must be a whole number above 0."
  }
  validation {
    condition     = can(regex("^([0-9]+(ns|us|ms|s|m|h))+$", var.runners.unassigned_ceiling))
    error_message = "runners.unassigned_ceiling: a duration, such as 1h or 90m."
  }
  validation {
    condition     = alltrue([for e in var.runners.mandatory_extras : can(regex("^[a-z0-9-]+$", e))])
    error_message = "runners.mandatory_extras: names such as s3-cache."
  }
  validation {
    condition     = length(var.runners.custom_tags) <= 20 && alltrue([for k in keys(var.runners.custom_tags) : !startswith(lower(k), "runs-on")])
    error_message = "runners.custom_tags: at most 20, and no key starting with runs-on."
  }
  validation {
    condition     = can(regex("^([A-Za-z0-9+=._:@ -]{1,128})?$", var.runners.cost_allocation_tag))
    error_message = "runners.cost_allocation_tag: at most 128 letters, digits, spaces and + = . _ : @ -."
  }
  validation {
    condition     = var.runners.cache_expiration_in_days >= 1 && floor(var.runners.cache_expiration_in_days) == var.runners.cache_expiration_in_days
    error_message = "runners.cache_expiration_in_days must be a whole number above 0."
  }
  validation {
    condition     = alltrue([for p in var.runners.pull_through_prefixes : can(regex("^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$", p))])
    error_message = "runners.pull_through_prefixes: ECR repository prefixes."
  }
  validation {
    condition     = var.runners.docker_hub_prefix == "" || contains(var.runners.pull_through_prefixes, var.runners.docker_hub_prefix)
    error_message = "runners.docker_hub_prefix: one of runners.pull_through_prefixes."
  }
}

variable "efs" {
  description = "An EFS file system for the stack ({ file_system_id = \"fs-...\" }; null turns efs off), mounted at /mnt/efs, read and write, where extras=efs asks for it, each product in a directory of its own through an access point the module makes (/github, /sandbox, /agents). The module sets its policy (replacing any) before the controller starts, and deletes it with the stack: it refuses clients without IAM or TLS. Make its mount targets from the efs_file_system_id output, which comes after the policy, and allow TCP 2049 from the VPC IPv4 CIDR or from security_group_id, isolated_security_group_id when present, and any egress.security_groups named by fleets or Flex. A file system made in the same configuration works: its id may be unknown at plan time"
  type = object({
    file_system_id = string
  })
  default = null
  validation {
    condition     = var.efs == null || can(regex("^fs-[0-9a-f]{8,40}$", var.efs.file_system_id))
    error_message = "efs.file_system_id: fs-...."
  }
}

# --- Controller

variable "controller" {
  description = <<-EOT
    Controller ECS service and operational settings:
    - size: Fargate task CPU/memory ("512/1024", "1024/2048", "2048/4096", or "4096/8192").
    - log_level: Controller and sandboxd log level ("debug", "info", or "warn").
    - maintenance_mode: Set ECS desired count to 0 (running sandboxes continue; no new launches or terminations).
    - status_page: Serve the public status page at status_page_url. false removes its public function URL; a make_app stack keeps it for the App setup pages, which answer 404 once the App exists.
  EOT
  type = object({
    size             = optional(string, "512/1024")
    log_level        = optional(string, "info")
    maintenance_mode = optional(bool, false)
    status_page      = optional(bool, true)
  })
  default = {}
  validation {
    condition     = contains(["512/1024", "1024/2048", "2048/4096", "4096/8192"], var.controller.size)
    error_message = "controller.size: 512/1024, 1024/2048, 2048/4096 or 4096/8192."
  }
  validation {
    condition     = contains(["debug", "info", "warn"], var.controller.log_level)
    error_message = "controller.log_level: debug, info or warn."
  }
}

# --- Monitoring and cost controls

variable "monitoring" {
  description = <<-EOT
    CloudWatch alarms, dashboard, alerts and cost controls (set alert_slack_webhook_url separately as a sensitive variable):
    - cloudwatch_alarms: Enable CloudWatch alarms (always on when byoc = true).
    - cloudwatch_dashboard: Create the CloudWatch dashboard (output dashboard_url).
    - alarm_email: Email address subscribed to the stack's SNS alarm topic.
    - alarm_actions: Additional SNS topic ARNs notified alongside the stack's alarm topic.
    - job_queue_alarm_seconds: p95 job queue duration threshold (seconds) for the jobs-waiting alarm (default 300).
    - budget_daily_usd: Daily AWS cost budget for the stack's sandboxes (by runners.cost_allocation_tag); 0 disables it.
    - cost_reports: Cost Explorer report cadence ("no", "daily", "weekly", or "monthly") sent to the alarm topic.
  EOT
  type = object({
    cloudwatch_alarms       = optional(bool, true)
    cloudwatch_dashboard    = optional(bool, true)
    alarm_email             = optional(string, "")
    alarm_actions           = optional(list(string), [])
    job_queue_alarm_seconds = optional(number, 300)
    budget_daily_usd        = optional(number, 0)
    cost_reports            = optional(string, "daily")
  })
  default = {}
  validation {
    condition     = var.monitoring.budget_daily_usd >= 0
    error_message = "monitoring.budget_daily_usd must be 0 or greater."
  }
  validation {
    condition     = contains(["no", "daily", "weekly", "monthly"], var.monitoring.cost_reports)
    error_message = "monitoring.cost_reports: no, daily, weekly or monthly."
  }
}

variable "alert_slack_webhook_url" {
  description = "A Slack incoming webhook that gets the alarm topic's alerts (v3's AlertTopicSlackWebhookUrl); empty sends none. Kept separate from `monitoring` so it stays marked sensitive in Terraform plans"
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.alert_slack_webhook_url == "" || startswith(var.alert_slack_webhook_url, "https://hooks.slack.com/")
    error_message = "alert_slack_webhook_url: a https://hooks.slack.com/ URL."
  }
}

# --- OpenTelemetry

variable "otel" {
  description = <<-EOT
    OpenTelemetry OTLP/HTTP export settings (set otel_headers separately as a sensitive variable):
    - endpoint: OTLP/HTTP collector base URL (https://otlp.example.com or http:// inside the VPC); empty disables export.
    - temporality: Metrics temporality ("cumulative" or "delta").
    - resource_attributes: Extra OTel resource attributes map (keys without =, commas or spaces; not service.*, host.id or host.name).
    - controller: Signals the controller exports (subset of ["metrics", "logs", "traces"]).
    - sandboxes: Signals every sandbox exports (subset of ["metrics", "logs", "traces"]); empty exports only when extras=otel.
  EOT
  type = object({
    endpoint            = optional(string, "")
    temporality         = optional(string, "cumulative")
    resource_attributes = optional(map(string), {})
    controller          = optional(list(string), ["metrics", "logs", "traces"])
    sandboxes           = optional(list(string), [])
  })
  default = {}
  validation {
    condition     = var.otel.endpoint == "" || can(regex("^https?://[^\\s?#@]+$", var.otel.endpoint))
    error_message = "otel.endpoint: an http(s) URL without credentials, query or fragment."
  }
  validation {
    condition     = contains(["cumulative", "delta"], var.otel.temporality)
    error_message = "otel.temporality: cumulative or delta."
  }
  validation {
    condition     = alltrue([for k in keys(var.otel.resource_attributes) : can(regex("^[^=,\\s]+$", k)) && !startswith(k, "service.") && !contains(["host.id", "host.name"], k)])
    error_message = "otel.resource_attributes: keys without =, commas or spaces, and not service.*, host.id or host.name (RunsOn's to set)."
  }
  validation {
    condition     = alltrue([for s in var.otel.controller : contains(["metrics", "logs", "traces"], s)])
    error_message = "otel.controller: metrics, logs or traces."
  }
  validation {
    condition     = alltrue([for s in var.otel.sandboxes : contains(["metrics", "logs", "traces"], s)])
    error_message = "otel.sandboxes: metrics, logs or traces."
  }
}

variable "otel_headers" {
  description = "The OTLP collector's headers, key=value pairs joined with commas, percent-encoded values, as OTEL_EXPORTER_OTLP_HEADERS. Kept in a secret and separate from `otel` so it stays marked sensitive in Terraform plans; every job can read it, so give an ingestion-only key"
  type        = string
  default     = ""
  sensitive   = true
}

# --- Bootstrap (advanced)

variable "bootstrap" {
  description = "The runs-on/bootstrap release every sandbox runs first, pinned by hash"
  type = object({
    tag            = string
    sha256_x64     = string
    sha256_arm64   = string
    sha256_windows = string
  })
  default = {
    tag            = "v0.1.12"
    sha256_x64     = "a387bf964c573daabaf753d42213bfec5931b9a71d01325442253e6caa3dd115"
    sha256_arm64   = "9fa9eda93563557a67b6ebcf3311a772c274f71bc2b6121af056b0778f185d2f"
    sha256_windows = "16b9c4c582d761ebc47a3f7f8e04d4300440e00beb80d100b859b4a7782dd118"
  }
  validation {
    condition     = can(regex("^v[0-9]+[.][0-9]+[.][0-9]+$", var.bootstrap.tag)) && alltrue([for h in [var.bootstrap.sha256_x64, var.bootstrap.sha256_arm64, var.bootstrap.sha256_windows] : can(regex("^[0-9a-f]{64}$", h))])
    error_message = "bootstrap: a vX.Y.Z tag, and each sha256 64 lowercase hex digits."
  }
}
