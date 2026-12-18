# Linux runners for a RunsOn v4 stack in AWS Nitro Sandboxes, on EC2
# instances you launch.
#
# Each instance is an enrolled host of the stack (docs/v4/BYOC.md in the
# monorepo): this example launches it with Nitro Enclaves on, and the
# instance reserves the guests' memory, enrolls itself with its own instance
# role, then runs each job in a fresh Firecracker microVM that is a Nitro
# Sandbox (no KVM, no nested virtualization, no bare metal). The guests are
# RunsOn's Ubuntu 26 image, the one its EC2 runners boot: the instance
# makes a volume of the AMI's snapshot, imports it, and does so again when
# a newer AMI is published. The stack needs Hosts enabled and a host pool
# (README.md).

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

data "aws_subnet" "this" {
  id = var.subnet_id
}

# x86_64 or arm64 (Graviton), from each instance type.
data "aws_ec2_instance_type" "this" {
  for_each      = toset([for h in var.hosts : coalesce(h.instance_type, var.instance_type)])
  instance_type = each.key
}

# Amazon Linux 2023 with the 6.18 kernel: the first with the Nitro Sandbox
# driver.
data "aws_ssm_parameter" "ami" {
  for_each = local.archs
  name     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-6.18-${each.key}"
}

locals {
  host_types = { for name, h in var.hosts : name => coalesce(h.instance_type, var.instance_type) }
  host_archs = { for name, type in local.host_types : name => data.aws_ec2_instance_type.this[type].supported_architectures[0] }
  archs      = toset(values(local.host_archs))
  # As uname -m names it: the stack's binaries and Firecracker's releases.
  machine = { x86_64 = "x86_64", arm64 = "aarch64" }

  bucket_arn = "arn:${data.aws_partition.current.partition}:s3:::${var.bucket_name}"
  ec2_arn    = "arn:${data.aws_partition.current.partition}:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}"

  # The guests' image each host follows, in a tag it reads from its
  # metadata every hour: an AMI of yours, or the newest AMI of an owner
  # whose name starts with a prefix ("<owner>/<prefix>").
  guest_image = { for arch in local.archs : arch => (
    var.guest_image.ami_ids[arch] != "" ? var.guest_image.ami_ids[arch] :
    "${var.guest_image.owner}/${var.guest_image.name_prefix}-${arch == "arm64" ? "arm64" : "x64"}"
  ) }
  # Not the stack's own tag (runs-on-stack-name): its controller terminates
  # every instance that carries it and is not one of its sandboxes.
  tags = merge(var.tags, { "runs-on-hosts-of" = var.stack_name })
}

# A host's id names its objects in the stack bucket and its certificate. The
# stack binds an id to the first key that enrolls under it, so a replaced
# instance needs a new one:
#   terraform apply -replace='random_id.host["nitro-1"]'
resource "random_id" "host" {
  for_each    = var.hosts
  byte_length = 8

  keepers = {
    instance_type = local.host_types[each.key]
    subnet_id     = var.subnet_id
  }
}

# One role per instance, confined to its own host id: it downloads
# runs-on-hostd, and writes its own invitation and certificate request. It
# cannot enroll another host, and the stack keeps an enrolled host's name,
# labels and key whatever is written later.
resource "aws_iam_role" "host" {
  for_each = var.hosts
  name     = "${var.stack_name}-nitro-${each.key}"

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

# The guests' image comes from an AMI's snapshot: the host makes a volume
# of it, attaches it to itself, copies it and deletes it. It can make
# volumes of the image owner's snapshots only, tagged as its own image
# volumes, attach them to an instance
# tagged with its host id only (itself), and delete no other volume.
resource "aws_iam_role_policy" "guest_image" {
  for_each = var.hosts
  name     = "guest-image"
  role     = aws_iam_role.host[each.key].id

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
        # Of the image owner's snapshots only: a snapshot's ARN names no
        # account, and the host must not read the others of yours. When the
        # owner is this account, also require runs-on-nitro-guest-image=true
        # so a host cannot make volumes of unrelated snapshots in the account.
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
        Condition = { StringEquals = { "aws:RequestTag/runs-on-guest-image-of" = random_id.host[each.key].hex } }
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
        Condition = { StringEquals = { "aws:ResourceTag/runs-on-guest-image-of" = random_id.host[each.key].hex } }
      },
      {
        Sid       = "AttachedToItself"
        Effect    = "Allow"
        Action    = ["ec2:AttachVolume", "ec2:DetachVolume"]
        Resource  = "${local.ec2_arn}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/runs-on-host" = random_id.host[each.key].hex } }
      },
    ]
  })
}

resource "aws_iam_role_policy" "enroll" {
  for_each = var.hosts
  name     = "enroll"
  role     = aws_iam_role.host[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Hostd"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${local.bucket_arn}/bin/hostd-linux-${local.machine[local.host_archs[each.key]]}"
      },
      {
        Sid    = "EnrollAsItsHostId"
        Effect = "Allow"
        Action = "s3:PutObject"
        Resource = [
          "${local.bucket_arn}/hosts/${random_id.host[each.key].hex}/enrollment.json",
          "${local.bucket_arn}/hosts/${random_id.host[each.key].hex}/csr.pem",
        ]
      },
      {
        Sid      = "ItsCertificate"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${local.bucket_arn}/hosts/${random_id.host[each.key].hex}/host.json"
      },
    ]
  })
}

# Session Manager is the way in (no SSH key, no inbound rule).
resource "aws_iam_role_policy_attachment" "ssm" {
  for_each   = var.session_manager ? var.hosts : {}
  role       = aws_iam_role.host[each.key].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "host" {
  for_each = var.hosts
  name     = aws_iam_role.host[each.key].name
  role     = aws_iam_role.host[each.key].name

  tags = local.tags
}

resource "aws_security_group" "hosts" {
  count       = length(var.security_group_ids) == 0 ? 1 : 0
  name        = "${var.stack_name}-nitro-hosts"
  description = "RunsOn Nitro hosts: outbound only"
  vpc_id      = data.aws_subnet.this.vpc_id

  egress {
    description = "The stack (S3, SQS, STS, IAM Roles Anywhere), GitHub and the internet for the guests"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.tags, { Name = "${var.stack_name}-nitro-hosts" })
}

resource "aws_instance" "host" {
  for_each = var.hosts

  ami                    = var.ami_ids[local.host_archs[each.key]] != "" ? var.ami_ids[local.host_archs[each.key]] : nonsensitive(data.aws_ssm_parameter.ami[local.host_archs[each.key]].value)
  instance_type          = local.host_types[each.key]
  subnet_id              = var.subnet_id
  vpc_security_group_ids = length(var.security_group_ids) == 0 ? aws_security_group.hosts[*].id : var.security_group_ids
  iam_instance_profile   = aws_iam_instance_profile.host[each.key].name

  # A Nitro Sandbox is a child VM of the instance through the Nitro
  # Enclaves device: it can only be turned on at launch or while stopped.
  enclave_options {
    enabled = true
  }

  # The script runs at every boot and every hour, and skips what is done:
  # its first run reserves the guests' memory and restarts the instance.
  user_data = templatefile("${path.module}/user-data.sh.tmpl", {
    region               = var.aws_region
    stack                = var.stack_name
    bucket               = var.bucket_name
    host_id              = random_id.host[each.key].hex
    name                 = each.key
    image_volumes_of     = random_id.host[each.key].hex
    image_volumes_shared = false
    host_id_prefix       = ""
    hostd_args           = ""
    labels               = each.value.group
    machine              = local.machine[local.host_archs[each.key]]
    guest_image          = var.guest_image.name
    slots                = var.slots
    guests_cpus          = var.guests_vcpus
    guests_mib           = var.guests_memory_mib
    kernel_url           = try(var.confidential_kernel[local.host_archs[each.key]].url, "")
    kernel_sha256        = try(var.confidential_kernel[local.host_archs[each.key]].sha256, "")
    firecracker_url      = var.firecracker[local.host_archs[each.key]].url
    firecracker_sha256   = var.firecracker[local.host_archs[each.key]].sha256
  })

  # The host reads its tags from its metadata (the guests' image to
  # follow); a guest never reaches the metadata service.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "enabled"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_gb
    throughput  = 250
    encrypted   = true
  }

  # runs-on-guest-image changes in place: the host imports the new image
  # within the hour, and its next guests boot it.
  tags = merge(local.tags, {
    Name                  = "${var.stack_name}-${each.key}"
    "runs-on-host"        = random_id.host[each.key].hex
    "runs-on-guest-image" = local.guest_image[local.host_archs[each.key]]
  })
  volume_tags = merge(local.tags, { Name = "${var.stack_name}-${each.key}" })

  lifecycle {
    # A new AMI or user data replaces no host by itself: a replaced
    # instance is a new host (a new id), and its running jobs are lost.
    ignore_changes       = [ami, user_data]
    replace_triggered_by = [random_id.host[each.key]]
  }

  depends_on = [aws_iam_role_policy.enroll, aws_iam_role_policy.guest_image]
}
