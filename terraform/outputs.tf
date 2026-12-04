output "instance_id" {
  description = "EC2 instance id, used by the deploy workflow"
  value       = aws_instance.app.id
}

output "public_ip" {
  description = "Public address of the app"
  value       = aws_instance.app.public_ip
}

output "app_url" {
  description = "Smoke-test URL"
  value       = "http://${aws_instance.app.public_ip}:${var.app_port}/health"
}

output "log_group" {
  description = "CloudWatch Logs group receiving container stdout"
  value       = aws_cloudwatch_log_group.app.name
}

output "ssm_shell_command" {
  description = "Open a shell without SSH"
  value       = "aws ssm start-session --target ${aws_instance.app.id}"
}
