resource "aws_db_subnet_group" "main" {
  name        = "${local.name}-db"
  description = "SitePulse database subnets (two private subnets in different AZs)"
  subnet_ids  = aws_subnet.private[*].id

  tags = { Name = "${local.name}-db" }
}

resource "aws_db_instance" "main" {
  identifier = "${local.name}-postgres"

  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  db_name  = var.db_name
  username = var.db_username
  port     = 5432

  # RDS generates the master password, stores it in AWS Secrets Manager and
  # rotates it. No password is configured in Terraform, so none is in the code,
  # the variables, the outputs or the state.
  manage_master_user_password = true

  allocated_storage = var.db_allocated_storage_gb
  storage_type      = "gp3"
  storage_encrypted = true

  # Private, single-AZ (cost control), reachable only from the application host.
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.database.id]
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period = var.db_backup_retention_days
  copy_tags_to_snapshot   = true

  auto_minor_version_upgrade = true
  apply_immediately          = false

  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = var.db_skip_final_snapshot
  final_snapshot_identifier = var.db_skip_final_snapshot ? null : "${local.name}-postgres-final"

  tags = { Name = "${local.name}-postgres" }
}
