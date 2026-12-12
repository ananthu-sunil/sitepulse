# No output contains a password. The RDS-managed secret is exposed by ARN only.

output "vpc_id" {
  description = "ID of the VPC."
  value       = aws_vpc.main.id
}

output "ec2_instance_id" {
  description = "EC2 instance ID. Use it with: aws ssm start-session --target <id>"
  value       = aws_instance.app.id
}

output "ec2_public_ip" {
  description = "Public IPv4 address of the EC2 instance. It changes if the instance is stopped and started."
  value       = aws_instance.app.public_ip
}

output "app_url" {
  description = "Application URL (HTTP, port 8080). Reachable only from allowed_app_cidrs."
  value       = "http://${aws_instance.app.public_ip}:8080"
}

output "rds_address" {
  description = "Database host name, for the database URL."
  value       = aws_db_instance.main.address
}

output "rds_port" {
  description = "Database port."
  value       = aws_db_instance.main.port
}

output "rds_endpoint" {
  description = "Database endpoint as host:port."
  value       = aws_db_instance.main.endpoint
}

output "rds_master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the RDS-managed master credentials (ARN only, never the password)."
  value       = aws_db_instance.main.master_user_secret[0].secret_arn
}

output "database_name" {
  description = "Name of the initial database."
  value       = aws_db_instance.main.db_name
}

output "database_username" {
  description = "Master username (not a secret)."
  value       = aws_db_instance.main.username
}

output "database_url_parameter_name" {
  description = "SSM parameter the instance may read. Create it manually; see the README."
  value       = var.database_url_parameter_name
}

output "github_deploy_role_arn" {
  description = "IAM role that GitHub Actions assumes (through OIDC) to deploy. Not a secret."
  value       = aws_iam_role.github_deploy.arn
}

output "deploy_ssm_document_name" {
  description = "Name of the SSM command document the deployment role may send."
  value       = aws_ssm_document.deploy.name
}

output "github_actions_variables" {
  description = "Values to set as GitHub repository VARIABLES (Settings > Secrets and variables > Actions > Variables). None of them is a secret."
  value = {
    AWS_DEPLOY_ROLE_ARN       = aws_iam_role.github_deploy.arn
    SITEPULSE_INSTANCE_ID     = aws_instance.app.id
    SITEPULSE_DEPLOY_DOCUMENT = aws_ssm_document.deploy.name
  }
}
