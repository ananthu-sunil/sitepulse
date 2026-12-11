# Two security groups. Rules are separate resources so the two groups can
# reference each other without a dependency cycle.

# --- EC2 application host ---------------------------------------------------

resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "SitePulse application host"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-app" }
}

# No SSH. Administration uses SSM Session Manager, which only needs outbound 443.
resource "aws_vpc_security_group_ingress_rule" "app_http" {
  for_each = toset(var.allowed_app_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "SitePulse application port from an allowed CIDR"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
}

# ECR, SSM, Secrets Manager/STS and package repositories are all HTTPS.
resource "aws_vpc_security_group_egress_rule" "app_https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs (ECR, SSM) and monitored sites"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# The worker scans user-supplied http:// targets.
resource "aws_vpc_security_group_egress_rule" "app_http_scan" {
  security_group_id = aws_security_group.app.id
  description       = "HTTP to monitored sites"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "app_to_database" {
  security_group_id            = aws_security_group.app.id
  description                  = "PostgreSQL to the database"
  referenced_security_group_id = aws_security_group.database.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# --- RDS ---------------------------------------------------------------------

resource "aws_security_group" "database" {
  name        = "${local.name}-database"
  description = "SitePulse PostgreSQL database"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-database" }
}

resource "aws_vpc_security_group_ingress_rule" "database_from_app" {
  security_group_id            = aws_security_group.database.id
  description                  = "PostgreSQL from the application host only"
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
