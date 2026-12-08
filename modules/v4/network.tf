# The network: the module's own VPC, with vpc_id empty (a public subnet in
# each of availability_zone_count zones, and with private set a private
# subnet in each, behind one NAT gateway in the first, as the stack makes),
# or yours (vpc_id, public_subnet_ids, private_subnet_ids). Each zone's
# resources are count index n, so a VPC made with two zones gets the
# third's on the next apply and keeps the others.

locals {
  own_vpc            = var.network.vpc_id == ""
  own_private        = local.own_vpc && var.network.private != "false"
  own_firewall       = local.own_vpc && var.network.firewall_policy_arn != ""
  vpc_id             = local.own_vpc ? aws_vpc.this[0].id : var.network.vpc_id
  public_subnet_ids  = local.own_vpc ? aws_subnet.public[*].id : var.network.public_subnet_ids
  private_subnet_ids = local.own_vpc ? aws_subnet.private[*].id : var.network.private_subnet_ids
  # availability_zone_count, or up to three of the region's zones. A count
  # set explicitly is known at plan time even when the zone list is read at
  # apply (a module depends_on); the list's postcondition (main.tf) checks
  # the region has that many.
  zone_count = coalesce(var.network.availability_zone_count, min(3, length(data.aws_availability_zones.available.names)))
  zones      = slice(data.aws_availability_zones.available.names, 0, min(local.zone_count, length(data.aws_availability_zones.available.names)))
  # Each zone's sixteenth of the VPC for its firewall subnet: the third
  # zone's takes the one below the first two's, the last free one.
  firewall_netnums = [14, 15, 13]
}

resource "terraform_data" "network_check" {
  lifecycle {
    precondition {
      condition     = local.own_vpc ? (length(var.network.public_subnet_ids) == 0 && length(var.network.private_subnet_ids) == 0) : length(var.network.public_subnet_ids) > 0
      error_message = "Give network.vpc_id with network.public_subnet_ids (and optionally network.private_subnet_ids), or none of them for the module's own VPC."
    }
    precondition {
      condition     = local.own_vpc || var.network.private == "false" || length(var.network.private_subnet_ids) > 0
      error_message = "With network.vpc_id, network.private needs network.private_subnet_ids (subnets of vpc_id with a NAT route)."
    }
    precondition {
      condition     = local.own_vpc || var.network.firewall_policy_arn == ""
      error_message = "network.firewall_policy_arn filters the module's own VPC; route your VPC through your firewall yourself."
    }
    precondition {
      condition     = var.network.firewall_policy_arn == "" || !var.network.ipv6_enabled
      error_message = "The firewall filters IPv4 only: with network.firewall_policy_arn, keep network.ipv6_enabled false so no egress bypasses it."
    }
  }
}

# Dual stack, as v3's VPC: the sandboxes take an IPv6 address with
# network.ipv6_enabled (their launch templates; the subnets assign none).
resource "aws_vpc" "this" {
  count                            = local.own_vpc ? 1 : 0
  cidr_block                       = var.network.vpc_cidr_block
  assign_generated_ipv6_cidr_block = true
  enable_dns_support               = true
  enable_dns_hostnames             = true
  tags                             = merge(local.tags, { Name = local.name })
}

resource "aws_internet_gateway" "this" {
  count  = local.own_vpc ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = local.name })
}

# One route table per public subnet: with network_firewall_policy_arn, each
# zone's IPv4 egress goes through that zone's firewall endpoint (stateful
# rules see both directions only on one endpoint).
resource "aws_route_table" "public" {
  count  = local.own_vpc ? local.zone_count : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${local.name}-public-${count.index + 1}" })
  lifecycle {
    create_before_destroy = true # as aws_subnet.public: after the S3 endpoint
  }
}

resource "aws_route" "public" {
  count                  = local.own_vpc ? local.zone_count : 0
  route_table_id         = aws_route_table.public[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = local.own_firewall ? null : aws_internet_gateway.this[0].id
  vpc_endpoint_id        = local.own_firewall ? local.firewall_endpoints[local.zones[count.index]] : null
}

# IPv6 is not filtered, as v3 (keep ipv6_enabled false with a firewall).
resource "aws_route" "public_ipv6" {
  count                       = local.own_vpc ? local.zone_count : 0
  route_table_id              = aws_route_table.public[count.index].id
  destination_ipv6_cidr_block = "::/0"
  gateway_id                  = aws_internet_gateway.this[0].id
}

resource "aws_subnet" "public" {
  count                   = local.own_vpc ? local.zone_count : 0
  vpc_id                  = aws_vpc.this[0].id
  availability_zone       = local.zones[count.index]
  cidr_block              = cidrsubnet(aws_vpc.this[0].cidr_block, 4, count.index)
  ipv6_cidr_block         = cidrsubnet(aws_vpc.this[0].ipv6_cidr_block, 8, count.index)
  map_public_ip_on_launch = true
  tags                    = merge(local.tags, { Name = "${local.name}-public-${count.index + 1}" })
  # A zone dropped (availability_zone_count 3 to 2) loses its subnets and
  # route table only after what uses them has left (the controller, the
  # firewall endpoint, the S3 endpoint): Terraform would otherwise delete
  # them first, and fail while they are in use.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route_table_association" "public" {
  count          = local.own_vpc ? local.zone_count : 0
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public[count.index].id
}

resource "aws_eip" "nat" {
  count  = local.own_private ? 1 : 0
  domain = "vpc"
  tags   = merge(local.tags, { Name = "${local.name}-nat" })
}

resource "aws_nat_gateway" "this" {
  count         = local.own_private ? 1 : 0
  allocation_id = aws_eip.nat[0].id
  subnet_id     = aws_subnet.public[0].id
  tags          = merge(local.tags, { Name = local.name })
  depends_on    = [aws_internet_gateway.this]
}

resource "aws_route_table" "private" {
  count  = local.own_private ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${local.name}-private" })
}

resource "aws_route" "private" {
  count                  = local.own_private ? 1 : 0
  route_table_id         = aws_route_table.private[0].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[0].id
}

resource "aws_egress_only_internet_gateway" "this" {
  count  = local.own_private ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = local.name })
}

resource "aws_route" "private_ipv6" {
  count                       = local.own_private ? 1 : 0
  route_table_id              = aws_route_table.private[0].id
  destination_ipv6_cidr_block = "::/0"
  egress_only_gateway_id      = aws_egress_only_internet_gateway.this[0].id
}

resource "aws_subnet" "private" {
  count             = local.own_private ? local.zone_count : 0
  vpc_id            = aws_vpc.this[0].id
  availability_zone = local.zones[count.index]
  cidr_block        = cidrsubnet(aws_vpc.this[0].cidr_block, 4, 8 + count.index)
  ipv6_cidr_block   = cidrsubnet(aws_vpc.this[0].ipv6_cidr_block, 8, 8 + count.index)
  tags              = merge(local.tags, { Name = "${local.name}-private-${count.index + 1}" })
  lifecycle {
    create_before_destroy = true # as aws_subnet.public
  }
}

resource "aws_route_table_association" "private" {
  count          = local.own_private ? local.zone_count : 0
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[0].id
}

# S3 traffic (cache, bootstrap) takes a gateway endpoint: free, and off the NAT.
resource "aws_vpc_endpoint" "s3" {
  count             = local.own_vpc ? 1 : 0
  vpc_id            = aws_vpc.this[0].id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = concat(aws_route_table.public[*].id, aws_route_table.private[*].id)
  tags              = merge(local.tags, { Name = "${local.name}-s3" })
}

# AWS Network Firewall, as v3 (network_firewall_policy_arn: a policy you
# manage): one endpoint per zone, in its own subnet (a zone added later gets
# its endpoint in place). The public subnets' IPv4 egress, and so the
# NAT's, goes through their zone's endpoint, and the internet gateway's edge
# route table sends the replies back through it. S3 still takes the gateway
# endpoint.
resource "aws_subnet" "firewall" {
  count             = local.own_firewall ? local.zone_count : 0
  vpc_id            = aws_vpc.this[0].id
  availability_zone = local.zones[count.index]
  cidr_block        = cidrsubnet(aws_vpc.this[0].cidr_block, 4, local.firewall_netnums[count.index])
  tags              = merge(local.tags, { Name = "${local.name}-firewall-${count.index + 1}" })
  lifecycle {
    create_before_destroy = true # as aws_subnet.public
  }
}

resource "aws_route_table" "firewall" {
  count  = local.own_firewall ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${local.name}-firewall" })
}

resource "aws_route" "firewall" {
  count                  = local.own_firewall ? 1 : 0
  route_table_id         = aws_route_table.firewall[0].id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this[0].id
}

resource "aws_route_table_association" "firewall" {
  count          = local.own_firewall ? local.zone_count : 0
  subnet_id      = aws_subnet.firewall[count.index].id
  route_table_id = aws_route_table.firewall[0].id
}

resource "aws_networkfirewall_firewall" "this" {
  count               = local.own_firewall ? 1 : 0
  name                = local.name
  firewall_policy_arn = var.network.firewall_policy_arn
  vpc_id              = aws_vpc.this[0].id
  delete_protection   = false
  dynamic "subnet_mapping" {
    for_each = aws_subnet.firewall[*].id
    content {
      subnet_id = subnet_mapping.value
    }
  }
  tags = local.tags
}

locals {
  # Each zone's endpoint.
  firewall_endpoints = local.own_firewall ? { for s in aws_networkfirewall_firewall.this[0].firewall_status[0].sync_states : s.availability_zone => s.attachment[0].endpoint_id } : {}
}

resource "aws_cloudwatch_log_group" "firewall" {
  count             = local.own_firewall ? 1 : 0
  name              = "/aws/network-firewall/${local.name}"
  retention_in_days = 30
  tags              = local.tags
}

resource "aws_networkfirewall_logging_configuration" "this" {
  count        = local.own_firewall ? 1 : 0
  firewall_arn = aws_networkfirewall_firewall.this[0].arn
  logging_configuration {
    dynamic "log_destination_config" {
      for_each = ["ALERT", "FLOW"]
      content {
        log_destination      = { logGroup = aws_cloudwatch_log_group.firewall[0].name }
        log_destination_type = "CloudWatchLogs"
        log_type             = log_destination_config.value
      }
    }
  }
}

resource "aws_route_table" "edge" {
  count  = local.own_firewall ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${local.name}-edge" })
}

resource "aws_route_table_association" "edge" {
  count          = local.own_firewall ? 1 : 0
  gateway_id     = aws_internet_gateway.this[0].id
  route_table_id = aws_route_table.edge[0].id
}

resource "aws_route" "edge" {
  count                  = local.own_firewall ? local.zone_count : 0
  route_table_id         = aws_route_table.edge[0].id
  destination_cidr_block = aws_subnet.public[count.index].cidr_block
  vpc_endpoint_id        = local.firewall_endpoints[local.zones[count.index]]
}
