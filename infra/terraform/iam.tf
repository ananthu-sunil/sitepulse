# EC2 instance role: Session Manager, ECR image pulls, and read access to one
# SSM parameter. Nothing else.

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2" {
  name               = "${local.name}-ec2"
  description        = "SitePulse EC2 host: SSM Session Manager, ECR pull, database URL parameter"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

# Lets the SSM agent register the instance and open Session Manager sessions.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Read-only access to pull images from ECR.
resource "aws_iam_role_policy_attachment" "ecr_read" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# The deployment and boot-recovery scripts read the database URL with
# `aws ssm get-parameter --with-decryption`. That needs ssm:GetParameter on this
# single parameter. No kms:Decrypt is granted: the parameter is expected to use
# the default AWS managed key (alias/aws/ssm), which does not need one.
data "aws_iam_policy_document" "database_url_parameter" {
  statement {
    sid       = "ReadDatabaseUrlParameter"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:${data.aws_partition.current.partition}:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${var.database_url_parameter_name}"]
  }
}

resource "aws_iam_role_policy" "database_url_parameter" {
  name   = "read-database-url-parameter"
  role   = aws_iam_role.ec2.id
  policy = data.aws_iam_policy_document.database_url_parameter.json
}

# Docker's awslogs log driver runs inside dockerd on the host and uses this role to ship
# container logs. It needs exactly two actions, only on the streams of the four SitePulse
# log groups. There is no logs:CreateLogGroup (Terraform owns the groups), no
# logs:DescribeLogGroups and no wildcard group.
data "aws_iam_policy_document" "cloudwatch_logs" {
  statement {
    sid     = "WriteContainerLogsToSitePulseLogGroups"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [
      for name in sort(keys(aws_cloudwatch_log_group.app)) :
      "arn:${data.aws_partition.current.partition}:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:${aws_cloudwatch_log_group.app[name].name}:log-stream:*"
    ]
  }
}

resource "aws_iam_role_policy" "cloudwatch_logs" {
  name   = "write-container-logs"
  role   = aws_iam_role.ec2.name
  policy = data.aws_iam_policy_document.cloudwatch_logs.json
}

resource "aws_iam_instance_profile" "ec2" {
  name = "${local.name}-ec2"
  role = aws_iam_role.ec2.name
}
