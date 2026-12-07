output "hosts" {
  description = "Each host's id (as `roc stack byoc ls` shows it) and instance."
  value = {
    for name, _ in var.hosts : name => {
      host_id     = random_id.host[name].hex
      instance_id = aws_instance.host[name].id
    }
  }
}

output "setup_log_command" {
  description = "Follow a host's setup: its log, through Session Manager."
  value       = { for name, _ in var.hosts : name => "aws ssm start-session --region ${var.aws_region} --target ${aws_instance.host[name].id} --document-name AWS-StartInteractiveCommand --parameters command='sudo tail -f /var/log/runs-on-setup.log'" }
}
