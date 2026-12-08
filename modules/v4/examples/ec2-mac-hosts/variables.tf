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
  description = "The Macs, by name. Each enrolls into its BYOC `group` (lowercase letters, digits and dashes), which a runner names with `backend: byoc/<group>`."
  type = map(object({
    group = optional(string, "mac")
  }))
  default = { "mac-1" = {} }
}

variable "subnet_id" {
  description = "The Macs' subnet. It needs a route to the internet (a public subnet with public addresses on launch, or a NAT gateway): the Macs dial out only. Its Availability Zone must offer the instance type."
  type        = string
}

variable "security_group_ids" {
  description = "The Macs' security groups. Empty makes one with outbound traffic only."
  type        = list(string)
  default     = []
}

variable "instance_type" {
  description = "The EC2 Mac instance type, Apple silicon: mac2.metal (M1, 16 GiB), mac2-m2.metal (24 GiB), mac2-m2pro.metal (32 GiB), mac-m4.metal (24 GiB), mac-m4pro.metal (48 GiB)."
  type        = string
  default     = "mac2.metal"
}

variable "macos_version" {
  description = "The macOS major version of Amazon's AMI, when `ami_id` is empty. Keep it at the guest images' version or above: a guest newer than its host may not start."
  type        = string
  default     = "26"
}

variable "ami_id" {
  description = "A macOS AMI of your own (arm64_mac) instead of Amazon's latest."
  type        = string
  default     = ""
}

variable "root_volume_gb" {
  description = "The root volume's size, GiB: the guest images live there (a Cirrus Labs Xcode image is 140 GiB once pulled), unless `internal_disk` holds them."
  type        = number
  default     = 300
}

variable "guest_image" {
  description = "The guests' default macOS image, a Tart image: `ghcr.io/cirruslabs/macos-tahoe-xcode:27.2` (Xcode and its simulators), `ghcr.io/cirruslabs/macos-tahoe-base:latest` (Homebrew and the common tools), or yours in the account's ECR under `<stack>/hosts/`. A pool's `hosts.image` wins over it."
  type        = string
}

variable "slots" {
  description = "Concurrent guests per Mac: 2 at most (Apple's licence)."
  type        = number
  default     = 2

  validation {
    condition     = var.slots == 1 || var.slots == 2
    error_message = "A Mac runs one or two macOS VMs."
  }
}

variable "guests_memory_mib" {
  description = "The memory the guests of one Mac may share, MiB: leave the host 4 GiB. 12288 fits two 6 GiB guests on mac2.metal."
  type        = number
  default     = 12288
}

variable "internal_disk" {
  description = "The mount point of the Mac's internal SSD, to keep the VMs there (`/Volumes/Data` on mac2.metal, about 200 GiB free). Guests are then restored from saved VMs in a few seconds instead of booted in 35: from the EBS root volume a restore is slower than a boot, so without it saved VMs are off. The internal SSD is erased when the instance stops or terminates."
  type        = string
  default     = ""
}

variable "session_manager" {
  description = "Let AWS Systems Manager Session Manager reach the Macs (their only way in: they have no SSH key)."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags for every resource."
  type        = map(string)
  default     = {}
}
