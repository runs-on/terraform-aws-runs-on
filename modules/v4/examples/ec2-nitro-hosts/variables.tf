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

variable "hosts" {
  description = "The instances, by name. Each enrolls into its BYOC `group` (lowercase letters, digits and dashes), which a runner names with `backend: byoc/<group>`."
  type = map(object({
    group         = optional(string, "nitro")
    instance_type = optional(string) # instead of var.instance_type
  }))
  default = { "nitro-1" = {} }
}

variable "subnet_id" {
  description = "The instances' subnet. It needs a route to the internet (a public subnet with public addresses on launch, or a NAT gateway): the hosts dial out only."
  type        = string
}

variable "security_group_ids" {
  description = "The instances' security groups. Empty makes one with outbound traffic only."
  type        = list(string)
  default     = []
}

variable "instance_type" {
  description = "A Nitro instance type that supports Nitro Enclaves (not a burstable one), x86_64 or arm64 (Graviton), with local NVMe drives (a `d` in its name, such as m8id, or m8gd for Graviton): its guests are of its architecture and share its vCPUs, and their images and disks go on the drives. A host's own `instance_type` wins."
  type        = string
  default     = "m8id.2xlarge"
}

variable "ami_ids" {
  description = "AMIs of your own, by architecture, instead of Amazon Linux 2023 with the 6.18 kernel: with the Nitro Sandbox driver, grubby, dnf, the AWS CLI and cloud-init."
  type        = object({ x86_64 = optional(string, ""), arm64 = optional(string, "") })
  default     = {}
}

variable "root_volume_gb" {
  description = "The root volume's size, GiB: the host's system. The guests' image and disks go on the instance's NVMe drives. On an instance type without them they go here: count 72 GiB (the system, and the image twice while a new one is imported) plus 46 GiB per slot, as the host keeps room for a guest's disk to reach its full size, the image plus 16 GiB (ubuntu26-full)."
  type        = number
  default     = 30
}

variable "slots" {
  description = "Concurrent guests per instance: as many as fit `guests_vcpus` and `guests_memory_mib` at the pool's size, and no more than the instance's Nitro slots (40 on a 2xlarge)."
  type        = number
  default     = 6
}

variable "guests_vcpus" {
  description = "The vCPUs the guests of one instance may share. They float over the instance's vCPUs, so the sum may exceed them: 12 on a 2xlarge (8 vCPUs) is 1.5 guest vCPUs per vCPU, six guests of 2."
  type        = number
  default     = 12
}

variable "guests_memory_mib" {
  description = "The memory the guests of one instance may share, MiB. It is reserved at boot and lost to the host: leave the host 4 GiB or more. 24576 fits six 4 GiB guests on a 32 GiB instance."
  type        = number
  default     = 24576
}

variable "guest_image" {
  description = "The guests' image: an AMI whose root snapshot each host imports under `name`, the image its guests boot when a pool's `hosts.image` names no other. By default each host follows RunsOn's newest Ubuntu 26 image, the one RunsOn's EC2 runners boot: it looks for a newer AMI every hour, and its next guests boot it. `ami_ids` pins one per architecture, owned by `owner`: the host's role can make a volume of that account's snapshots only, so for an AMI of your own set `owner` to your account id, which lets a host read every snapshot of yours in the region that it can decrypt (an AMI of your own built from it: an ext4 root labelled cloudimg-rootfs with its kernel, systemd, the runner in /home/runner); a change of it reaches the hosts within the hour, without replacing them."
  type = object({
    name        = optional(string, "ubuntu26-full")
    owner       = optional(string, "135269210855")
    name_prefix = optional(string, "runs-on-v2.2-ubuntu26-full")
    ami_ids     = optional(object({ x86_64 = optional(string, ""), arm64 = optional(string, "") }), {})
  })
  default = {}
}

variable "confidential_kernel" {
  description = "A guest kernel with virtio DMB support and its SHA-256, by architecture (an EFI bzImage on x86_64, an Image on arm64), such as one built from Amazon Linux's 6.18 with Firecracker's guest configuration. With one, the hosts of that architecture run their guests as confidential Nitro Sandboxes, whose memory the host cannot read, and the guests boot it instead of the image's kernel: no module of the image loads, so it must have built in what your jobs need (Docker's netfilter and overlay). Without one (the default) the guests boot the image's kernel in direct mode: Ubuntu's kernel has no virtio DMB. Read at a host's launch only."
  type = map(object({
    url    = string
    sha256 = string
  }))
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
  description = "Let AWS Systems Manager Session Manager reach the instances (their only way in: they have no SSH key)."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags for every resource."
  type        = map(string)
  default     = {}
}
