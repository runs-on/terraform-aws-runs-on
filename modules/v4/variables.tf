# The stack's parameters (deploy/v4/stack.yaml), in Terraform's terms, and
# what the module adds for your own network and IAM rules.

variable "name" {
  description = "The stack's name (the stack name of a CloudFormation install): it names every resource and tags what runs-ond launches"
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,39}$", var.name))
    error_message = "name: lowercase letters, digits and dashes, up to 40 characters, starting with a letter (bucket names hold it)."
  }
}

variable "env" {
  description = "The env= label of the jobs the stack runs (production, as in v3, also takes jobs without one), its pools' env and its /runs-on/v4/<env>/ parameters"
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
  default     = ["github", "sandbox"]
  validation {
    condition     = length(var.products) > 0 && alltrue([for p in var.products : contains(["github", "sandbox", "claude_code"], p)])
    error_message = "products: one or more of github, sandbox, claude_code."
  }
}

variable "controller_image" {
  description = "The runs-ond image (with its agents) the stack runs as an ECS service, by digest; a release names it"
  type        = string
  default     = "public.ecr.aws/c5h5o9k1/runs-on/runs-on@sha256:59b73876e97960d6127a95bcdcbff08a71585e9a119486a3249c98939a8cbc0c"
}

variable "controller_size" {
  description = "The controller task's CPU units and memory (MiB), CPU/MEMORY"
  type        = string
  default     = "512/1024"
  validation {
    condition     = contains(["512/1024", "1024/2048", "2048/4096", "4096/8192"], var.controller_size)
    error_message = "controller_size: 512/1024, 1024/2048, 2048/4096 or 4096/8192."
  }
}

variable "config" {
  description = "The stack's config, YAML or JSON (file(\"stack.yml\"), or jsonencode() of an object): its github, sandbox and claude_code sections, and the runners and images they and the jobs may name besides the built-in ones (runs-on.yml's format). Written to config/stack.yml in the stack's bucket (and in the Terraform state: no secrets; the license key and other secrets are SecureString parameters under /runs-on/v4/<env>/). Terraform then owns it: roc stack config apply refuses to change it without --force, and the next apply puts the module's back. The controller restarts with a change within a minute, and keeps running on the previous config when it refuses the new one (roc stack config check validates a file first). Empty: the config is roc stack config apply's, and the controller writes a default one (no pools) on its first start"
  type        = string
  default     = ""
  validation {
    condition     = var.config == "" || can(keys(yamldecode(var.config)))
    error_message = "config: a YAML or JSON object (file(\"stack.yml\"), or jsonencode() of an object)."
  }
}

# --- GitHub

variable "github_app_secret_arn" {
  description = "Secrets Manager secret holding the GitHub App github uses (v3's format, so a v3 stack's works). Empty, the module creates one through its setup page (the github_app_setup_url output)"
  type        = string
  default     = ""
  validation {
    condition     = can(regex("^(arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+)?$", var.github_app_secret_arn))
    error_message = "github_app_secret_arn: a Secrets Manager secret ARN, or empty."
  }
}

variable "github_organization" {
  description = "The GitHub organization whose jobs the stack runs. Its setup page creates the GitHub App there, and takes no App another owner holds"
  type        = string
  default     = ""
  validation {
    condition     = can(regex("^[A-Za-z0-9-]*$", var.github_organization))
    error_message = "github_organization: an organization login."
  }
}

variable "github_url" {
  description = "Where the GitHub App lives: https://github.com, a GHE.com tenant (https://<name>.ghe.com) or a GitHub Enterprise Server"
  type        = string
  default     = "https://github.com"
  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.github_url))
    error_message = "github_url: https://host, without a path."
  }
}

variable "github_webhook" {
  description = "Public webhook endpoint for GitHub workflow_job events (when github is in products). When false, no public webhook Lambda URL, API Gateway or WAF is created: github.flex jobs still run via the polling reconciler (~2-3 min pickup delay), while github.fleets runner scale sets are unaffected"
  type        = bool
  default     = true
}

variable "enable_waf" {
  description = "v3's EnableWAF: GitHub's webhooks reach the stack through a regional API Gateway and AWS WAFv2 web ACL that admits only GitHub's webhook addresses (github.com only)"
  type        = bool
  default     = false
}

# --- Network

variable "vpc_id" {
  description = "An existing VPC, with public_subnet_ids; empty makes the module's own VPC (vpc_cidr_block, private)"
  type        = string
  default     = ""
}

variable "public_subnet_ids" {
  description = "Public subnets of vpc_id (a route to an internet gateway, public IPs), where sandboxes launch; empty with the module's own VPC"
  type        = list(string)
  default     = []
}

variable "private_subnet_ids" {
  description = "Subnets of vpc_id with a NAT route, for private=true jobs (optional)"
  type        = list(string)
  default     = []
}

variable "vpc_cidr_block" {
  description = "The module's own VPC (without vpc_id), /16 to /20, not overlapping VPCs it will peer with; changing it replaces the VPC"
  type        = string
  default     = "10.1.0.0/16"
  validation {
    condition     = can(cidrhost(var.vpc_cidr_block, 0)) && tonumber(split("/", var.vpc_cidr_block)[1]) >= 16 && tonumber(split("/", var.vpc_cidr_block)[1]) <= 20
    error_message = "vpc_cidr_block: an IPv4 range from /16 to /20."
  }
}

variable "availability_zone_count" {
  description = "Availability zones of the module's own VPC (without vpc_id), each with a public subnet, and a private and a firewall subnet when those are on. Runners launch in whichever zone has capacity, so 3 finds spot and on-demand capacity more often. Unset (null), up to three of the region's zones: 3, or 2 in us-west-1; 2 or 3 forces the count, and the plan stops in a region with fewer. A VPC made with two gets the third zone's subnets on the next apply, and keeps its other subnets"
  type        = number
  default     = null
  validation {
    condition     = contains([2, 3], coalesce(var.availability_zone_count, 3))
    error_message = "availability_zone_count: 2 or 3, or null for up to three of the region's zones."
  }
}

variable "private" {
  description = "Private networking, as v3: \"true\", private=true jobs launch in private subnets (a static egress IP); \"always\", every job but private=false ones; \"only\", every job and the controller (unless controller_subnet_ids). With the module's own VPC, it adds a private subnet in each zone, all behind one NAT gateway in the first (NAT costs, one static egress IP); with yours, give private_subnet_ids"
  type        = string
  default     = "false"
  validation {
    condition     = contains(["false", "true", "always", "only"], var.private)
    error_message = "private: false, true, always or only."
  }
}

variable "ipv6_enabled" {
  description = "Give the sandboxes an IPv6 address too, as v3 (off may help with Docker Hub rate limits; private sandboxes then also leave through an egress-only gateway, not the NAT's static IP). With vpc_id, its subnets need IPv6 CIDRs"
  type        = bool
  default     = false
}

variable "network_firewall_policy_arn" {
  description = "An AWS Network Firewall policy (yours, with its rule groups) to filter the module's own VPC's egress, as v3: one firewall endpoint per zone (about $0.40/h each, plus data); S3 still takes the gateway endpoint; IPv6 is not filtered, so ipv6_enabled must stay false"
  type        = string
  default     = ""
  validation {
    condition     = can(regex("^(arn:aws[a-z-]*:network-firewall:[a-z0-9-]+:[0-9]{12}:firewall-policy/.+)?$", var.network_firewall_policy_arn))
    error_message = "network_firewall_policy_arn: an AWS Network Firewall policy ARN, or empty."
  }
}

variable "controller_subnet_ids" {
  description = "Subnets for the controller task, with a NAT route (it then gets no public IP). Empty: the public subnets, with a public IP"
  type        = list(string)
  default     = []
}

variable "controller_security_group_ids" {
  description = "Security groups added to the controller task's (outbound only), for your endpoints or egress rules"
  type        = list(string)
  default     = []
}

variable "sandbox_security_group_ids" {
  description = "Security groups added to the sandboxes' for CI jobs, for your endpoints, EFS or peered services (their inbound rules open the sandboxes too, local servers included). The sandbox API's sandboxes and the agents' sessions (isolated) never get them"
  type        = list(string)
  default     = []
}

# --- Sandboxes

variable "root_volume_gib" {
  description = "Linux sandboxes' default root volume size (GiB)"
  type        = number
  default     = 40
  validation {
    condition     = var.root_volume_gib >= 1 && floor(var.root_volume_gib) == var.root_volume_gib
    error_message = "root_volume_gib must be a whole number above 0."
  }
}

variable "encrypt_ebs" {
  description = "Encrypt the sandboxes' root volumes with the account's EBS key (about 10 s more at boot); sticky disks are always encrypted"
  type        = bool
  default     = false
}

variable "spot_circuit_breaker" {
  description = "Spot off for RECOVERY minutes after TRIP interruptions within WINDOW minutes (TRIP/WINDOW/RECOVERY), or false"
  type        = string
  default     = "2/15/30"
}

variable "unassigned_ceiling" {
  description = "sandboxd powers off after this long without an assignment"
  type        = string
  default     = "1h"
  validation {
    condition     = can(regex("^([0-9]+(ns|us|ms|s|m|h))+$", var.unassigned_ceiling))
    error_message = "unassigned_ceiling: a duration, such as 1h or 90m."
  }
}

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

variable "cache_expiration_in_days" {
  description = "Days the cache bucket keeps Magic Cache entries"
  type        = number
  default     = 10
  validation {
    condition     = var.cache_expiration_in_days >= 1 && floor(var.cache_expiration_in_days) == var.cache_expiration_in_days
    error_message = "cache_expiration_in_days must be a whole number above 0."
  }
}


variable "efs" {
  description = "An EFS file system for the stack ({ file_system_id = \"fs-...\" }; null turns efs off), mounted at /mnt/efs, read and write, where extras=efs asks for it (a job's label, a sandbox's machine.extras, an agent's runner), each product in a directory of its own through an access point the module makes: /github for jobs, /sandbox for the sandbox API's EC2 sandboxes, /agents for the agents' sessions. The module sets its policy (replacing any) before the controller starts, and deletes it with the stack: it refuses clients without IAM or TLS. Make its mount targets from the efs_file_system_id output, which comes after the policy (on the apply that adds them, a job that asks for efs before they exist fails to mount), and let them accept NFS from the CI sandboxes' security group (output security_group_id) and, with the sandbox API or agents, from the isolated sandboxes' (isolated_security_group_id). A file system made in the same configuration works: its id may be unknown at plan time"
  type = object({
    file_system_id = string
  })
  default = null
  validation {
    condition     = var.efs == null || can(regex("^fs-[0-9a-f]{8,40}$", var.efs.file_system_id))
    error_message = "efs.file_system_id: fs-...."
  }
}

variable "pull_through_prefixes" {
  description = "Repository prefixes of the account's ECR pull-through rules (docker-hub, ghcr, ...), which extras=ecr-pull-through pulls through; the role reaches <prefix>/* only. The rules stay yours"
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.pull_through_prefixes : can(regex("^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$", p))])
    error_message = "pull_through_prefixes: ECR repository prefixes."
  }
}

variable "docker_hub_prefix" {
  description = "The one of pull_through_prefixes whose rule mirrors registry-1.docker.io without an upstream prefix; extras=ecr-pull-through then sends the job's Docker Hub pulls through it. Empty sends none"
  type        = string
  default     = ""
  validation {
    condition     = var.docker_hub_prefix == "" || contains(var.pull_through_prefixes, var.docker_hub_prefix)
    error_message = "docker_hub_prefix: one of pull_through_prefixes."
  }
}

variable "controller_policy_arns" {
  description = "Managed IAM policies added to the controller's role (v3's AppCustomPolicy)"
  type        = list(string)
  default     = []
}

variable "runner_custom_tags" {
  description = "Tags of every sandbox's instance and volumes, as v3's RunnerCustomTags (keys cannot start with runs-on, at most 20)"
  type        = map(string)
  default     = {}
  validation {
    condition     = length(var.runner_custom_tags) <= 20 && alltrue([for k in keys(var.runner_custom_tags) : !startswith(lower(k), "runs-on")])
    error_message = "runner_custom_tags: at most 20, and no key starting with runs-on."
  }
}

variable "cost_allocation_tag" {
  description = "The tag key whose value is the stack's name on every sandbox's instance and volumes, as v3, for cost allocation (set default_tags on your provider for the module's own resources); empty adds none"
  type        = string
  default     = "stack"
  validation {
    condition     = can(regex("^([A-Za-z0-9+=._:@ -]{1,128})?$", var.cost_allocation_tag))
    error_message = "cost_allocation_tag: at most 128 letters, digits, spaces and + = . _ : @ -."
  }
}

variable "mandatory_extras" {
  description = "Extras on for every Linux runner whatever its labels (s3-cache, git-cache...), as v3's MandatoryExtras"
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for e in var.mandatory_extras : can(regex("^[a-z0-9-]+$", e))])
    error_message = "mandatory_extras: names such as s3-cache."
  }
}

variable "log_level" {
  description = "The controller's and sandboxd's log level (v3's LoggerLevel): debug, info or warn"
  type        = string
  default     = "info"
  validation {
    condition     = contains(["debug", "info", "warn"], var.log_level)
    error_message = "log_level: debug, info or warn."
  }
}

variable "budget_daily_usd" {
  description = "A daily AWS cost budget for the stack's sandboxes, by the cost allocation tag (which the controller activates in Billing when the account may), alerting the alarm topic above it (v3's AppBudgetDailyUsd); 0 makes none"
  type        = number
  default     = 0
  validation {
    condition     = var.budget_daily_usd >= 0
    error_message = "budget_daily_usd must be 0 or greater."
  }
}

variable "cost_reports" {
  description = "v3's cost report of the stack's last two weeks (Cost Explorer, by the cost allocation tag), sent to the alarm topic (alarm_email, alert_slack_webhook_url) at 00:05 UTC every day, Monday or first of the month: daily, weekly, monthly, or no"
  type        = string
  default     = "daily"
  validation {
    condition     = contains(["no", "daily", "weekly", "monthly"], var.cost_reports)
    error_message = "cost_reports: no, daily, weekly or monthly."
  }
}

variable "alert_slack_webhook_url" {
  description = "A Slack incoming webhook that gets the alarm topic's alerts (v3's AlertTopicSlackWebhookUrl); empty sends none"
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.alert_slack_webhook_url == "" || startswith(var.alert_slack_webhook_url, "https://hooks.slack.com/")
    error_message = "alert_slack_webhook_url: a https://hooks.slack.com/ URL."
  }
}

variable "maintenance_mode" {
  description = "Stop the controller (desired count 0), as v3; sandboxes keep running, and nothing new launches or ends until it is off again"
  type        = bool
  default     = false
}

variable "assignable_policy_arns" {
  description = "Managed IAM policies the stack's config may give to its runners and fleets across ec2, lambda and byoc/* (github, sandbox, claude_code), by name or ARN: the controller makes a role for each workload shape that names some, with its policies and that product's base policy. The controller sets these roles' trust, so list only policies you would give the controller itself. Empty makes none"
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for a in var.assignable_policy_arns : can(regex("^arn:aws[a-z-]*:iam::(aws|[0-9]{12}):policy/[^*?]+$", a))])
    error_message = "assignable_policy_arns: managed IAM policy ARNs, without wildcards (the controller's attach condition would take one as a pattern)."
  }
}

# --- IAM, alarms, lifecycle

variable "iam_path" {
  description = "Path of the module's IAM roles, instance profiles and policies. Default: /runs-on/<name>/, so that a policy can name all of a stack's roles (arn:aws:iam::<account>:role/runs-on/<name>/*)"
  type        = string
  default     = null
}

variable "permissions_boundary" {
  description = "A permissions boundary for the module's IAM roles"
  type        = string
  default     = null
}

variable "alarm_email" {
  description = "Email address subscribed to the stack's alarms (confirm the subscription email)"
  type        = string
  default     = ""
}

variable "alarm_actions" {
  description = "More alarm and OK actions (SNS topics), besides the stack's topic"
  type        = list(string)
  default     = []
}

variable "job_queue_alarm_seconds" {
  description = "The jobs-waiting alarm fires when the job queue time p95 stays above this"
  type        = number
  default     = 300
}

variable "tags" {
  description = "Tags on every resource the module makes (runs-ond adds the stack tag to what it launches)"
  type        = map(string)
  default     = {}
}

variable "otel_endpoint" {
  description = "An OTLP/HTTP collector's base URL (https://otlp.example.com, or http:// inside the VPC), v3's OtelExporterEndpoint. Empty sends nothing, and extras=otel exports nothing"
  type        = string
  default     = ""
  validation {
    condition     = var.otel_endpoint == "" || can(regex("^https?://[^\\s?#@]+$", var.otel_endpoint))
    error_message = "otel_endpoint: an http(s) URL without credentials, query or fragment."
  }
}

variable "otel_headers" {
  description = "The collector's headers, key=value pairs joined with commas, percent-encoded values, as OTEL_EXPORTER_OTLP_HEADERS. Kept in a secret; every job can read it, so give an ingestion-only key"
  type        = string
  default     = ""
  sensitive   = true
}

variable "otel_temporality" {
  description = "Metrics temporality: cumulative (Prometheus-style backends) or delta (SigNoz, Datadog)"
  type        = string
  default     = "cumulative"
  validation {
    condition     = contains(["cumulative", "delta"], var.otel_temporality)
    error_message = "otel_temporality: cumulative or delta."
  }
}

variable "otel_resource_attributes" {
  description = "Resource attributes on everything the collector gets from the stack (the controller and the sandboxes), v3's otel_resource_attributes as a map ({ team = \"ci\" }): one value for the whole stack, under RunsOn's own; not service.*, host.id or host.name. CloudWatch does not get them"
  type        = map(string)
  default     = {}
  validation {
    condition     = alltrue([for k in keys(var.otel_resource_attributes) : can(regex("^[^=,\\s]+$", k)) && !startswith(k, "service.") && !contains(["host.id", "host.name"], k)])
    error_message = "otel_resource_attributes: keys without =, commas or spaces, and not service.*, host.id or host.name (RunsOn's to set)."
  }
}

variable "otel_controller" {
  description = "What the controller sends the collector: metrics, logs, traces (one trace per sandbox). CloudWatch keeps its logs, and its metrics unless both cloudwatch_alarms and cloudwatch_dashboard are false"
  type        = list(string)
  default     = ["metrics", "logs", "traces"]
  validation {
    condition     = alltrue([for s in var.otel_controller : contains(["metrics", "logs", "traces"], s)])
    error_message = "otel_controller: metrics, logs or traces."
  }
}

variable "cloudwatch_alarms" {
  description = "The stack's alarms (up to 18 with byoc, about $2.70 a month), to alarm_email and alert_slack_webhook_url. Recommended for every stack but a dev or test one, and always on with byoc. With this or cloudwatch_dashboard, the controller's metrics go to CloudWatch (OTLP, about $0.50 a GB); with neither, the logs (which roc reads) and the collector's copy (otel_controller) stay"
  type        = bool
  default     = true
}

variable "cloudwatch_dashboard" {
  description = "The stack's CloudWatch dashboard (output dashboard_url): $3 a month past the account's first three"
  type        = bool
  default     = true
}

variable "canary" {
  description = "A sandbox of the default runner that runs `true`, started a minute after each controller start and then every 30 minutes while no work starts (about $1 a month on a stack with no work at all): proves the stack still starts work, on the status page and by the canary-failing alarm"
  type        = bool
  default     = true
}

variable "byoc" {
  description = "BYOC enrolled hosts (docs/v4/BYOC.md): machines you own run the sandboxes of runners with backend: byoc/<group>. Adds a KMS key ($1 a month), the hosts' roles, a Roles Anywhere profile and the hosts' events queue, and turns the stack's alarms on (cloudwatch_alarms), with the controller's CloudWatch metrics"
  type        = bool
  default     = false
}

variable "status_page" {
  description = "The stack's public status page (output status_page_url): health checks, states and counts only. false answers 404 (the App setup pages still work while the stack has no App)"
  type        = bool
  default     = true
}

variable "otel_sandboxes" {
  description = "What every sandbox sends the collector: metrics (the host's, for GitHub jobs), logs (sandboxd's), traces (in the sandbox's trace; jobs get TRACEPARENT). Empty: only jobs with extras=otel, as v3"
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for s in var.otel_sandboxes : contains(["metrics", "logs", "traces"], s)])
    error_message = "otel_sandboxes: metrics, logs or traces."
  }
}
