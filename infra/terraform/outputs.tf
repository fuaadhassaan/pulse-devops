output "instance_id" {
  value = module.app_host.instance_id
}

output "public_ip" {
  value = module.app_host.public_ip
}

output "app_url" {
  description = "Base URL of the service."
  value       = "http://${module.app_host.public_dns}"
}

output "log_group_name" {
  value = module.app_host.log_group_name
}

output "deploy_role_arn" {
  description = "Set as the AWS_DEPLOY_ROLE_ARN variable on the matching GitHub Environment."
  value       = aws_iam_role.deploy.arn
}

output "ssm_session_command" {
  description = "Shell access without SSH or an open port 22."
  value       = "aws ssm start-session --target ${module.app_host.instance_id} --region ${var.aws_region}"
}
