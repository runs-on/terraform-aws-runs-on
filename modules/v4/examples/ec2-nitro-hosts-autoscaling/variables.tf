variable "aws_region" {
  description = "The stack's region."
  type        = string
}

variable "stack_name" {
  description = "The RunsOn v4 stack's name (the CloudFormation stack, or the Terraform module's `name`). Its BYOC feature (`byoc = true` / `BYOC=true`) must be on."
  type        = string
}

variable "bucket_name" {
  description = "The stack's bucket: the CloudFormation stack's `BucketName` output, or the Terraform module's `bucket_name`."
  type        = string
}

variable "pool" {
  description = "The BYOC group these hosts enroll into (`backend: byoc/<pool>` on a runner) and the name of the fleet that uses it (`github.fleets.<pool>`): the Auto Scaling group scales on that fleet's use of the hosts."
  type        = string
  default     = "nitro"
}

variable "subnet_ids" {
  description = "The instances' subnets, in several availability zones (the stack's three: its SubnetIds output), so that the group finds capacity in another zone when one runs out. Each needs a route to the internet (a public subnet with public addresses on launch, or a NAT gateway): the hosts dial out only."
  type        = list(string)
}

variable "security_group_ids" {
  description = "The instances' security groups. Empty makes one with outbound traffic only."
  type        = list(string)
  default     = []
}

variable "instance_type" {
  description = "The hosts' instance type: any with Nitro Enclaves, x86_64 or Graviton, with local NVMe drives (a `d` in its name, such as m8id, or m8gd for Graviton), where the guests' image and disks go."
  type        = string
  default     = "m8id.2xlarge"
}

variable "fallback_instance_types" {
  description = "Other instance types the group launches, in this order, when a zone has no capacity for instance_type. Each must have Nitro Enclaves, the same architecture, at least the vCPUs and memory of instance_type, and local NVMe drives with room for var.slots guests: a host runs var.slots guests whatever its type."
  type        = list(string)
  default     = []
}

variable "spot" {
  description = "Run the hosts on spot instances. EC2 may take a host back on two minutes' notice: the jobs it runs then fail and rerun on-demand, as jobs of interrupted spot runners do (unless their runner says retry=false): on a host of the BYOC group that is not spot, else on a spot host. Give fallback_instance_types with it, so that the group finds capacity."
  type        = bool
  default     = false
}

variable "min_hosts" {
  description = "Hosts kept whatever the load, at least 1: the scaling policy multiplies the hosts in service."
  type        = number
  default     = 1

  validation {
    condition     = var.min_hosts >= 1
    error_message = "min_hosts must be at least 1: target tracking cannot scale a group out from zero."
  }
}

variable "max_hosts" {
  description = "Hosts at most."
  type        = number
  default     = 4
}

variable "target_utilization" {
  description = "The share of the hosts' guests the group aims to keep in use, in percent. Lower keeps more room for bursts."
  type        = number
  default     = 70
}

variable "scale_in_after" {
  description = "How long a host stays without a guest before the group may take it back (a Go duration)."
  type        = string
  default     = "5m"
}

variable "ami_id" {
  description = "An Amazon Linux 2023 AMI with a 6.18 or later kernel, instead of the latest."
  type        = string
  default     = ""
}

variable "root_volume_gb" {
  description = "The root volume, GiB: the host's system. The guests' image and disks go on the instance's NVMe drives. On an instance type without them they go here: count 72 GiB (the system, and the image twice while a new one is imported) plus 46 GiB per slot, as the host keeps room for a guest's disk to reach its full size, the image plus 16 GiB (ubuntu26-full)."
  type        = number
  default     = 30
}

variable "slots" {
  description = "Guests at once on a host."
  type        = number
  default     = 6
}

variable "guests_vcpus" {
  description = "vCPUs a host's guests may use together. They float over the instance's, so it may exceed them."
  type        = number
  default     = 12
}

variable "guests_memory_mib" {
  description = "Memory reserved for a host's guests at boot. Leave the host 4 GiB or more."
  type        = number
  default     = 24576
}

variable "guest_image" {
  description = "The guests' image, as in the ec2-nitro-hosts example: by default RunsOn's newest Ubuntu 26 image, followed every hour."
  type = object({
    name        = optional(string, "ubuntu26-full")
    owner       = optional(string, "135269210855")
    name_prefix = optional(string, "runs-on-v2.2-ubuntu26-full")
    ami_id      = optional(string, "")
  })
  default = {}
}

variable "firecracker" {
  description = "The Firecracker release the hosts install (1.18 or later) and its archive's SHA-256, by architecture."
  type = map(object({
    url    = string
    sha256 = string
  }))
  default = {
    x86_64 = {
      url    = "https://github.com/firecracker-microvm/firecracker/releases/download/v1.18.0/firecracker-v1.18.0-x86_64.tgz"
      sha256 = "1ac8eec866dd5eea14efecf6323e22b23eea24054545338a5b34bc5bca6623cd"
    }
    arm64 = {
      url    = "https://github.com/firecracker-microvm/firecracker/releases/download/v1.18.0/firecracker-v1.18.0-aarch64.tgz"
      sha256 = "2a6130ff0338901ff9d7fbd73ce046c6b1c6123889dc84a34d678aa53bd0c0c2"
    }
  }
}

variable "session_manager" {
  description = "Let operators reach the hosts through Session Manager."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags for everything this example creates."
  type        = map(string)
  default     = {}
}
