output "group" {
  description = "The Auto Scaling group of the hosts."
  value       = aws_autoscaling_group.hosts.name
}

output "pool_config" {
  description = "The runner and fleet to add to the stack's config (`roc stack config apply`): its jobs use `runs-on: runs-on/fleet=<pool>/env=<env>`."
  value       = <<-EOT
    runners:
      ${var.pool}:
        backend: byoc/${var.pool}
        platform: linux/${local.arch == "arm64" ? "arm64" : "x64"}
        cpu: 2
        ram: 4
    github:
      fleets:
        ${var.pool}:
          runner: ${var.pool}
  EOT
}
