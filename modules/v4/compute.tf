# The sandboxes' security group and launch templates. No image or instance
# type: every spec names its AMI and types (CreateFleet overrides). Group,
# token and Name tags are set per CreateFleet.

resource "aws_security_group" "sandboxes" {
  name_prefix = "${local.name}-sandboxes-"
  description = "${local.name} sandboxes (egress only)"
  vpc_id      = local.vpc_id
  egress {
    protocol         = "-1"
    from_port        = 0
    to_port          = 0
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
  tags = local.tags
  lifecycle {
    create_before_destroy = true
  }
}

# The isolated sandboxes' only group (the sandbox API's sandboxes, the
# agents' sessions): not the sandboxes' group above, which operators let
# their endpoints and services accept for CI jobs. EFS's mount targets
# admit both: each product mounts its own directory alone (access points,
# IAM).
resource "aws_security_group" "isolated" {
  count       = local.isolated ? 1 : 0
  name_prefix = "${local.name}-isolated-"
  description = "${local.name} isolated sandboxes (egress only)"
  vpc_id      = local.vpc_id
  egress {
    protocol         = "-1"
    from_port        = 0
    to_port          = 0
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
  tags = local.tags
  lifecycle {
    create_before_destroy = true
  }
}

locals {
  sandbox_security_groups = concat([aws_security_group.sandboxes.id], var.network.sandbox_security_group_ids)

  user_data_vars = {
    Stack                   = local.name
    Region                  = local.region
    Bucket                  = aws_s3_bucket.substrate.id
    CacheBucket             = aws_s3_bucket.cache.id
    EcrCacheUri             = aws_ecr_repository.cache.repository_url
    CacheBroker             = local.cache_broker_name
    EfsFileSystemId         = local.efs_id
    EfsGitHubAccessPoint    = join("", aws_efs_access_point.github[*].id)
    EfsSandboxAccessPoint   = join("", aws_efs_access_point.sandbox[*].id)
    EfsAgentsAccessPoint    = join("", aws_efs_access_point.agents[*].id)
    PullThroughPrefixesList = join(",", var.runners.pull_through_prefixes)
    DockerHubPrefix         = var.runners.docker_hub_prefix
    GitHubUrl               = var.github.url
    LogLevel                = var.controller.log_level
    AgentEventsQueue        = aws_sqs_queue.agent_events.id
    RoleId                  = aws_iam_role.instance.unique_id
    IsolatedRoleId          = local.sandbox ? aws_iam_role.isolated[0].unique_id : ""
    AgentRoleId             = local.agents ? aws_iam_role.agent[0].unique_id : ""
    UnassignedCeiling       = var.runners.unassigned_ceiling
    BootstrapTag            = var.bootstrap.tag
    BootstrapSha256X64      = var.bootstrap.sha256_x64
    BootstrapSha256Arm64    = var.bootstrap.sha256_arm64
    BootstrapSha256Windows  = var.bootstrap.sha256_windows
  }
  launch_tags = ["instance", "volume", "network-interface"]
}

resource "aws_launch_template" "linux" {
  name                                 = "${local.name}-linux"
  ebs_optimized                        = true
  instance_initiated_shutdown_behavior = "terminate"
  iam_instance_profile {
    arn = aws_iam_instance_profile.instance.arn
  }
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
    instance_metadata_tags      = "enabled" # sandboxd reads runs-on-idle
  }
  block_device_mappings {
    device_name = "/dev/sda1" # root device of the RunsOn Ubuntu AMIs
    ebs {
      volume_size           = var.runners.root_volume_gib
      volume_type           = "gp3"
      delete_on_termination = true
      encrypted             = var.runners.encrypt_ebs ? "true" : null
    }
  }
  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    delete_on_termination       = true
    ipv6_address_count          = var.network.ipv6_enabled ? 1 : 0
    security_groups             = local.sandbox_security_groups
  }
  dynamic "tag_specifications" {
    for_each = local.launch_tags
    content {
      resource_type = tag_specifications.value
      tags          = local.tags
    }
  }
  user_data = base64encode(templatefile("${path.module}/user-data/linux.sh.tmpl", local.user_data_vars))
  tags      = local.tags
}

# Windows sandboxes (Spec.Windows): the same instance, network and metadata
# settings; the root volume is the AMI's unless the spec sets one. EC2Launch
# v2 runs the user data at every boot (persist), so a stopped standby starts
# sandboxd again when it resumes.
resource "aws_launch_template" "windows" {
  name                                 = "${local.name}-windows"
  ebs_optimized                        = true
  instance_initiated_shutdown_behavior = "terminate"
  iam_instance_profile {
    arn = aws_iam_instance_profile.instance.arn
  }
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
    instance_metadata_tags      = "enabled"
  }
  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    delete_on_termination       = true
    ipv6_address_count          = var.network.ipv6_enabled ? 1 : 0
    security_groups             = local.sandbox_security_groups
  }
  dynamic "tag_specifications" {
    for_each = local.launch_tags
    content {
      resource_type = tag_specifications.value
      tags          = local.tags
    }
  }
  user_data = base64encode(templatefile("${path.module}/user-data/windows.cmd.tmpl", local.user_data_vars))
  tags      = local.tags
}
