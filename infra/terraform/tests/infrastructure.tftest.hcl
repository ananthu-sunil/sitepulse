# Offline tests: the AWS provider is mocked, so no credentials are needed and no
# AWS API is called. Run with: terraform test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  # The mocked document must still be valid JSON because the provider validates
  # it. The tests assert on the document's inputs instead of this output.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }

  mock_data "aws_ami" {
    defaults = {
      id = "ami-0123456789abcdef0"
    }
  }

  mock_data "aws_ec2_instance_type" {
    defaults = {
      supported_architectures = ["x86_64", "i386"]
    }
  }
}

variables {
  aws_region        = "eu-west-1"
  allowed_app_cidrs = ["203.0.113.10/32", "198.51.100.0/24"]
}

run "network_has_no_nat_and_private_database_subnets" {
  command = plan

  assert {
    condition     = aws_subnet.public.map_public_ip_on_launch && aws_subnet.public.cidr_block == "10.20.0.0/24"
    error_message = "The public subnet must be 10.20.0.0/24 and assign public IPs."
  }

  assert {
    condition     = length(aws_subnet.private) == 2 && alltrue([for s in aws_subnet.private : !s.map_public_ip_on_launch])
    error_message = "There must be exactly two private subnets that do not assign public IPs."
  }

  assert {
    condition     = aws_subnet.private[0].availability_zone != aws_subnet.private[1].availability_zone
    error_message = "The private subnets must be in different Availability Zones."
  }

  assert {
    condition     = one([for r in aws_route_table.public.route : r.cidr_block]) == "0.0.0.0/0"
    error_message = "The public route table must have exactly one route: 0.0.0.0/0 to the Internet Gateway."
  }
}

run "ec2_is_hardened_and_has_no_ssh" {
  command = plan

  assert {
    condition     = aws_instance.app.associate_public_ip_address
    error_message = "The instance must have a public IP (there is no NAT Gateway)."
  }

  assert {
    condition     = aws_instance.app.metadata_options[0].http_tokens == "required" && aws_instance.app.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDSv2 must be required with a hop limit of 1."
  }

  assert {
    condition     = aws_instance.app.root_block_device[0].encrypted
    error_message = "The root volume must be encrypted."
  }

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.app_http) == 2
    error_message = "There must be one ingress rule per allowed CIDR."
  }

  assert {
    condition = alltrue([
      for r in aws_vpc_security_group_ingress_rule.app_http :
      r.from_port == 8080 && r.to_port == 8080 && r.ip_protocol == "tcp"
    ])
    error_message = "The only inbound port must be TCP 8080 (never 22)."
  }
}

run "database_is_private_encrypted_and_has_no_password" {
  command = plan

  assert {
    condition     = !aws_db_instance.main.publicly_accessible && !aws_db_instance.main.multi_az
    error_message = "The database must be private and single-AZ."
  }

  assert {
    condition     = aws_db_instance.main.storage_encrypted
    error_message = "Database storage must be encrypted."
  }

  assert {
    condition     = aws_db_instance.main.manage_master_user_password == true && aws_db_instance.main.password == null
    error_message = "The password must be RDS-managed and never set in Terraform."
  }

  assert {
    condition     = aws_db_instance.main.engine == "postgres" && aws_db_instance.main.engine_version == "17"
    error_message = "The default database must be PostgreSQL 17, the version CI tests against."
  }

  assert {
    condition     = aws_db_instance.main.instance_class == "db.t4g.micro"
    error_message = "The default RDS instance class must be db.t4g.micro."
  }

  assert {
    condition     = aws_db_instance.main.db_name == "sitepulse" && aws_db_instance.main.backup_retention_period == 7
    error_message = "Unexpected database name or backup retention defaults."
  }

  assert {
    condition     = aws_db_instance.main.deletion_protection && !aws_db_instance.main.skip_final_snapshot
    error_message = "Deletion protection and the final snapshot must be on by default."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.database_from_app.from_port == 5432
    error_message = "The database may only accept PostgreSQL traffic."
  }
}

run "iam_is_scoped_to_one_parameter" {
  command = plan

  assert {
    condition     = data.aws_iam_policy_document.database_url_parameter.statement[0].resources == toset(["arn:aws:ssm:eu-west-1:123456789012:parameter/sitepulse/production/database-url"])
    error_message = "The custom policy must target exactly the database URL parameter."
  }

  assert {
    condition     = data.aws_iam_policy_document.database_url_parameter.statement[0].actions == toset(["ssm:GetParameter"])
    error_message = "The custom policy must allow only ssm:GetParameter."
  }

  assert {
    condition     = aws_iam_role_policy_attachment.ssm_core.policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" && aws_iam_role_policy_attachment.ecr_read.policy_arn == "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
    error_message = "Only the SSM and ECR read-only managed policies may be attached."
  }
}

run "empty_allowed_cidrs_opens_nothing" {
  command = plan

  variables {
    allowed_app_cidrs = []
  }

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.app_http) == 0
    error_message = "With no allowed CIDRs there must be no inbound rule."
  }
}

run "arm_instance_type_is_rejected" {
  command = plan

  override_data {
    target = data.aws_ec2_instance_type.selected
    values = {
      supported_architectures = ["arm64"]
    }
  }

  variables {
    instance_type = "t4g.small"
  }

  expect_failures = [aws_instance.app]
}

run "invalid_region_is_rejected" {
  command = plan

  variables {
    aws_region = "REPLACE-WITH-YOUR-REGION"
  }

  expect_failures = [var.aws_region]
}

run "invalid_vpc_cidr_is_rejected" {
  command = plan

  variables {
    vpc_cidr = "10.0.0.0/8"
  }

  expect_failures = [var.vpc_cidr]
}

run "invalid_allowed_cidr_is_rejected" {
  command = plan

  variables {
    allowed_app_cidrs = ["not-a-cidr"]
  }

  expect_failures = [var.allowed_app_cidrs]
}
