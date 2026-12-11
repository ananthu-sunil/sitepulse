resource "aws_instance" "app" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.app.id]
  iam_instance_profile        = aws_iam_instance_profile.ec2.name
  associate_public_ip_address = true

  # No key pair: there is no SSH. Use SSM Session Manager.

  # IMDSv2 only. A hop limit of 1 stops containers (one extra network hop) from
  # reaching the instance role credentials; only the host itself can use them.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true

    tags = { Name = "${local.name}-root" }
  }

  tags = { Name = "${local.name}-app" }

  lifecycle {
    # A newer AMI must not replace a running host. Replace deliberately instead
    # (terraform apply -replace=aws_instance.app).
    ignore_changes = [ami]

    precondition {
      condition     = contains(data.aws_ec2_instance_type.selected.supported_architectures, "x86_64")
      error_message = "instance_type ${var.instance_type} does not support x86_64. The CI pipeline publishes x86_64 images, so use an x86_64 type such as t3.small (not a Graviton type such as t4g)."
    }
  }
}
