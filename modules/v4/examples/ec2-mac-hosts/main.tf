# macOS runners for a RunsOn v4 stack on EC2 Mac Dedicated Hosts.
#
# Each Mac is an enrolled host of the stack (docs/v4/BYOC.md in the
# monorepo): this example allocates its Dedicated Host, launches its
# instance, and the instance enrolls itself at first boot with its own
# instance role, then runs each job in a fresh macOS VM (two at most per
# Mac, Apple's licence). The stack needs Hosts enabled and a host pool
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

data "aws_subnet" "this" {
  id = var.subnet_id
}

data "aws_ami" "macos" {
  count       = var.ami_id == "" ? 1 : 0
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["amzn-ec2-macos-${var.macos_version}.*"]
  }
  filter {
    name   = "architecture"
    values = ["arm64_mac"]
  }
}

locals {
  bucket_arn = "arn:${data.aws_partition.current.partition}:s3:::${var.bucket_name}"
  # Not the stack's own tag (runs-on-stack-name): its controller terminates
  # every instance that carries it and is not one of its sandboxes.
  tags = merge(var.tags, { "runs-on-hosts-of" = var.stack_name })
}

# A host's id names its objects in the stack bucket and its certificate. The
# stack binds an id to the first key that enrolls under it, so a replaced
# instance needs a new one:
#   terraform apply -replace='random_id.host["mac-1"]'
resource "random_id" "host" {
  for_each    = var.hosts
  byte_length = 8

  keepers = {
    instance_type = var.instance_type
    subnet_id     = var.subnet_id
  }
}

# A Mac Dedicated Host is billed for 24 hours at least: destroying one
# sooner fails until then.
resource "aws_ec2_host" "this" {
  for_each          = var.hosts
  instance_type     = var.instance_type
  availability_zone = data.aws_subnet.this.availability_zone
  auto_placement    = "off"

  tags = merge(local.tags, { Name = "${var.stack_name}-${each.key}" })
}

# One role per Mac, confined to its own host id: it downloads
# runs-on-hostd, and writes its own invitation and certificate request. It
# cannot enroll another host, and the stack keeps an enrolled host's name,
# labels and key whatever is written later.
resource "aws_iam_role" "host" {
  for_each = var.hosts
  name     = "${var.stack_name}-mac-${each.key}"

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
        Resource = "${local.bucket_arn}/bin/hostd-darwin-arm64"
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
  name        = "${var.stack_name}-mac-hosts"
  description = "RunsOn Mac hosts: outbound only"
  vpc_id      = data.aws_subnet.this.vpc_id

  egress {
    description = "The stack (S3, SQS, STS, IAM Roles Anywhere), GitHub and the internet for the guests"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.tags, { Name = "${var.stack_name}-mac-hosts" })
}

resource "aws_instance" "host" {
  for_each = var.hosts

  ami                    = var.ami_id != "" ? var.ami_id : data.aws_ami.macos[0].id
  instance_type          = var.instance_type
  tenancy                = "host"
  host_id                = aws_ec2_host.this[each.key].id
  subnet_id              = var.subnet_id
  vpc_security_group_ids = length(var.security_group_ids) == 0 ? aws_security_group.hosts[*].id : var.security_group_ids
  iam_instance_profile   = aws_iam_instance_profile.host[each.key].name

  # The script runs once, at the instance's first boot: a change to it
  # reaches a running Mac only through `runs-on-hostd install` there.
  user_data = templatefile("${path.module}/user-data.sh.tmpl", {
    region        = var.aws_region
    stack         = var.stack_name
    bucket        = var.bucket_name
    host_id       = random_id.host[each.key].hex
    name          = each.key
    labels        = each.value.group
    guest_image   = var.guest_image
    slots         = var.slots
    guests_mib    = var.guests_memory_mib
    internal_disk = var.internal_disk
  })

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_gb
    encrypted   = true
  }

  tags        = merge(local.tags, { Name = "${var.stack_name}-${each.key}" })
  volume_tags = merge(local.tags, { Name = "${var.stack_name}-${each.key}" })

  lifecycle {
    # A new macOS AMI replaces no Mac by itself: a replacement costs the
    # Dedicated Host's scrubbing (one to three hours before it takes an
    # instance again).
    ignore_changes       = [ami, user_data]
    replace_triggered_by = [random_id.host[each.key]]
  }

  depends_on = [aws_iam_role_policy.enroll]
}
