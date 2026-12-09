# Linux runners for a RunsOn v4 stack in AWS Nitro Sandboxes, on EC2
# instances of an Auto Scaling group that follows the load.
#
# The hosts are those of the ec2-nitro-hosts example (the same setup
# script), launched by a group instead of one by one: each instance makes
# its own host id, enrolls with the group's role and serves one host pool
# of the stack. The group adds hosts while the pool's jobs fill them and
# takes idle ones back; a host keeps itself from scale-in while it runs a
# job, and one the group terminates all the same finishes its jobs first.
# RunsOn itself scales nothing: the group, its sizes and its policy are
# yours, here.

terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.45"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_partition" "current" {}

data "aws_caller_identity" "current" {}

data "aws_subnet" "first" {
  id = var.subnet_ids[0]
}

data "aws_ec2_instance_type" "this" {
  instance_type = var.instance_type
}

# Amazon Linux 2023 with the 6.18 kernel: the first with the Nitro Sandbox
# driver.
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-6.18-${local.arch}"
}

locals {
  arch = data.aws_ec2_instance_type.this.supported_architectures[0]
  # As uname -m names it: the stack's binaries and Firecracker's releases.
  machine = { x86_64 = "x86_64", arm64 = "aarch64" }[local.arch]
  name    = "${var.stack_name}-${var.pool}-hosts"

  bucket_arn = "arn:${data.aws_partition.current.partition}:s3:::${var.bucket_name}"
  ec2_arn    = "arn:${data.aws_partition.current.partition}:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}"
  group_arn  = "arn:${data.aws_partition.current.partition}:autoscaling:${var.aws_region}:${data.aws_caller_identity.current.account_id}:autoScalingGroup:*:autoScalingGroupName/${local.name}"

  guest_image = var.guest_image.ami_id != "" ? var.guest_image.ami_id : "${var.guest_image.owner}/${var.guest_image.name_prefix}-${local.arch == "arm64" ? "arm64" : "x64"}"
  hook        = "runs-on-drain"
  # Not the stack's own tag (runs-on-stack-name): its controller terminates
  # every instance that carries it and is not one of its sandboxes.
  tags = merge(var.tags, { "runs-on-hosts-of" = var.stack_name })
}

# One role for the group's instances. An instance enrolls under an id it
# makes itself under the group's prefix, and the role reaches the
# enrollment objects of those ids alone (the group's record, below).
resource "aws_iam_role" "host" {
  name = local.name

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.tags
}

# The group's record in the stack's bucket: hosts whose id starts with its
# prefix are the group's, and the stack gives them these labels whatever
# they ask for. Instances make their ids under the prefix, and their role
# reaches no other id and not this record, so an instance that is taken
# over can enroll more hosts of this pool and of no other.
resource "random_id" "group" {
  byte_length = 4
}

resource "aws_s3_object" "group" {
  bucket       = var.bucket_name
  key          = "hosts/groups/${random_id.group.hex}.json"
  content      = jsonencode({ labels = [var.pool] })
  content_type = "application/json"
}

resource "aws_iam_role_policy" "enroll" {
  name = "enroll"
  role = aws_iam_role.host.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Hostd"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${local.bucket_arn}/bin/hostd-linux-${local.machine}"
      },
      {
        Sid    = "EnrollAsAHost"
        Effect = "Allow"
        Action = "s3:PutObject"
        Resource = [
          "${local.bucket_arn}/hosts/${random_id.group.hex}*/enrollment.json",
          "${local.bucket_arn}/hosts/${random_id.group.hex}*/csr.pem",
        ]
      },
      {
        Sid      = "ItsCertificate"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${local.bucket_arn}/hosts/${random_id.group.hex}*/host.json"
      },
    ]
  })
}

# The guests' image comes from an AMI's snapshot, as in ec2-nitro-hosts: a
# host makes a volume of it, attaches it to itself, copies it and deletes
# it. The volumes are tagged as the group's, and attach to its instances
# only.
resource "aws_iam_role_policy" "guest_image" {
  name = "guest-image"
  role = aws_iam_role.host.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "FindTheImage"
        Effect   = "Allow"
        Action   = ["ec2:DescribeImages", "ec2:DescribeVolumes"]
        Resource = "*"
      },
      {
        # Of the image owner's snapshots only; when the owner is this account,
        # also require runs-on-nitro-guest-image=true so hosts cannot make
        # volumes of unrelated snapshots in the account.
        Sid      = "VolumeOfAnImageSnapshot"
        Effect   = "Allow"
        Action   = "ec2:CreateVolume"
        Resource = "arn:${data.aws_partition.current.partition}:ec2:${var.aws_region}::snapshot/*"
        Condition = {
          StringEquals = merge(
            { "ec2:Owner" = var.guest_image.owner },
            var.guest_image.owner == data.aws_caller_identity.current.account_id ? { "ec2:ResourceTag/runs-on-nitro-guest-image" = "true" } : {},
          )
        }
      },
      {
        Sid       = "TaggedAsItsImageVolume"
        Effect    = "Allow"
        Action    = "ec2:CreateVolume"
        Resource  = "${local.ec2_arn}:volume/*"
        Condition = { StringEquals = { "aws:RequestTag/runs-on-guest-image-of" = local.name } }
      },
      {
        Sid       = "TagsAtCreation"
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = "${local.ec2_arn}:volume/*"
        Condition = { StringEquals = { "ec2:CreateAction" = "CreateVolume" } }
      },
      {
        Sid       = "ItsImageVolumes"
        Effect    = "Allow"
        Action    = ["ec2:AttachVolume", "ec2:DetachVolume", "ec2:DeleteVolume"]
        Resource  = "${local.ec2_arn}:volume/*"
        Condition = { StringEquals = { "aws:ResourceTag/runs-on-guest-image-of" = local.name } }
      },
      {
        Sid       = "AttachedToTheGroupsInstances"
        Effect    = "Allow"
        Action    = ["ec2:AttachVolume", "ec2:DetachVolume"]
        Resource  = "${local.ec2_arn}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/runs-on-host" = local.name } }
      },
    ]
  })
}

# What a host tells its group: that it is busy (scale-in protection on its
# own instance), and that it has left (the termination hook).
resource "aws_iam_role_policy" "scaling" {
  name = "scaling"
  role = aws_iam_role.host.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["autoscaling:SetInstanceProtection", "autoscaling:CompleteLifecycleAction", "autoscaling:RecordLifecycleActionHeartbeat"]
      Resource = local.group_arn
    }]
  })
}

# Session Manager is the way in (no SSH key, no inbound rule).
resource "aws_iam_role_policy_attachment" "ssm" {
  count      = var.session_manager ? 1 : 0
  role       = aws_iam_role.host.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "host" {
  name = local.name
  role = aws_iam_role.host.name

  tags = local.tags
}

resource "aws_security_group" "hosts" {
  count       = length(var.security_group_ids) == 0 ? 1 : 0
  name        = local.name
  description = "RunsOn Nitro hosts: outbound only"
  vpc_id      = data.aws_subnet.first.vpc_id

  egress {
    description = "The stack (S3, SQS, STS, IAM Roles Anywhere), GitHub and the internet for the guests"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.tags, { Name = local.name })
}

resource "aws_launch_template" "host" {
  name          = local.name
  image_id      = var.ami_id != "" ? var.ami_id : nonsensitive(data.aws_ssm_parameter.ami.value)
  instance_type = var.instance_type

  vpc_security_group_ids = length(var.security_group_ids) == 0 ? aws_security_group.hosts[*].id : var.security_group_ids

  iam_instance_profile {
    arn = aws_iam_instance_profile.host.arn
  }

  # A Nitro Sandbox is a child VM of the instance through the Nitro
  # Enclaves device.
  enclave_options {
    enabled = true
  }

  # The setup script of ec2-nitro-hosts. Without a host id and a name, each
  # instance makes its id and is named after itself.
  user_data = base64encode(templatefile("${path.module}/../ec2-nitro-hosts/user-data.sh.tmpl", {
    region               = var.aws_region
    stack                = var.stack_name
    bucket               = var.bucket_name
    host_id              = ""
    name                 = ""
    image_volumes_of     = local.name
    image_volumes_shared = true
    host_id_prefix       = random_id.group.hex
    labels               = var.pool
    machine              = local.machine
    guest_image          = var.guest_image.name
    slots                = var.slots
    guests_cpus          = var.guests_vcpus
    guests_mib           = var.guests_memory_mib
    kernel_url           = ""
    kernel_sha256        = ""
    firecracker_url      = var.firecracker[local.arch].url
    firecracker_sha256   = var.firecracker[local.arch].sha256
    hostd_args           = "-autoscaling-group ${local.name} -autoscaling-hook ${local.hook} -scale-in-after ${var.scale_in_after}"
  }))

  # The host reads its tags from its metadata (the guests' image to
  # follow); a guest never reaches the metadata service.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "enabled"
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_type = "gp3"
      volume_size = var.root_volume_gb
      throughput  = 250
      encrypted   = true
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(local.tags, { Name = local.name })
  }

  tags = local.tags
}

resource "aws_autoscaling_group" "hosts" {
  name                = local.name
  min_size            = var.min_hosts
  max_size            = var.max_hosts
  vpc_zone_identifier = var.subnet_ids

  # A host is not taken back during its setup, nor with a job: it lifts and
  # sets its own protection (runs-on-hostd -autoscaling-group).
  protect_from_scale_in = true
  # A host is ready three to four minutes after its launch (one restart,
  # then the guests' image).
  default_instance_warmup = 300
  health_check_type       = "EC2"
  # A spot launch can find no capacity in one zone: the group tries the
  # next by itself, and the apply does not wait for it to (it would fail on
  # the first refusal and leave the group tainted).
  wait_for_capacity_timeout = var.spot ? "0" : null
  # The scaling policy divides by it.
  enabled_metrics = ["GroupInServiceInstances"]

  dynamic "launch_template" {
    for_each = length(var.fallback_instance_types) == 0 && !var.spot ? [1] : []
    content {
      id      = aws_launch_template.host.id
      version = aws_launch_template.host.latest_version
    }
  }

  # With fallback types, a zone short of the first type launches the next
  # one, in the order given, rather than leaving the group short of hosts.
  # Spot hosts (var.spot) come from whichever of the types has the most
  # spare capacity for its price.
  dynamic "mixed_instances_policy" {
    for_each = length(var.fallback_instance_types) > 0 || var.spot ? [1] : []
    content {
      instances_distribution {
        on_demand_percentage_above_base_capacity = var.spot ? 0 : 100
        on_demand_allocation_strategy            = "prioritized"
        spot_allocation_strategy                 = var.spot ? "price-capacity-optimized" : null
      }
      launch_template {
        launch_template_specification {
          launch_template_id = aws_launch_template.host.id
          version            = aws_launch_template.host.latest_version
        }
        dynamic "override" {
          for_each = concat([var.instance_type], var.fallback_instance_types)
          content {
            instance_type = override.value
          }
        }
      }
    }
  }

  # A host the group terminates all the same waits here for its jobs to
  # finish, then completes the hook itself. The timeout is renewed by the
  # host's heartbeats, up to 48 hours.
  initial_lifecycle_hook {
    name                 = local.hook
    lifecycle_transition = "autoscaling:EC2_INSTANCE_TERMINATING"
    heartbeat_timeout    = 1800
    default_result       = "CONTINUE"
  }

  dynamic "tag" {
    for_each = merge(local.tags, {
      Name                  = local.name
      "runs-on-host"        = local.name
      "runs-on-guest-image" = local.guest_image
    })
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  lifecycle {
    # The policy sets it.
    ignore_changes = [desired_capacity]
  }

  depends_on = [aws_s3_object.group, aws_iam_role_policy.enroll, aws_iam_role_policy.guest_image, aws_iam_role_policy.scaling]
}

# The stack's controller publishes, every minute, the guests each host pool's
# jobs want: running on hosts, or waiting
# for a slot (RunsOn / HostPoolGuests). The group keeps that number, per
# host in service, at target_utilization of what a host holds: it adds as
# many hosts as a burst needs at once, and takes hosts back one by one after
# about 15 quiet minutes.
resource "aws_autoscaling_policy" "hosts" {
  name                   = local.name
  autoscaling_group_name = aws_autoscaling_group.hosts.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    target_value = var.slots * var.target_utilization / 100

    customized_metric_specification {
      metrics {
        id          = "wanted"
        return_data = false
        metric_stat {
          # The maximum: a controller deploy's overlap does not double it.
          stat   = "Maximum"
          period = 60
          metric {
            namespace   = "RunsOn"
            metric_name = "HostPoolGuests"
            dimensions {
              name  = "Stack"
              value = var.stack_name
            }
            dimensions {
              name  = "Pool"
              value = var.pool
            }
          }
        }
      }
      metrics {
        id          = "hosts"
        return_data = false
        metric_stat {
          stat   = "Average"
          period = 60
          metric {
            namespace   = "AWS/AutoScaling"
            metric_name = "GroupInServiceInstances"
            dimensions {
              name  = "AutoScalingGroupName"
              value = aws_autoscaling_group.hosts.name
            }
          }
        }
      }
      metrics {
        id          = "per_host"
        label       = "Guests wanted per host"
        expression  = "wanted / hosts"
        return_data = true
      }
    }
  }
}
