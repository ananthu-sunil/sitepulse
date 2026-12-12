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

  mock_data "aws_iam_openid_connect_provider" {
    defaults = {
      arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
    }
  }
}

variables {
  aws_region                 = "eu-west-1"
  allowed_app_cidrs          = ["203.0.113.10/32", "198.51.100.0/24"]
  github_oidc_subject_prefix = "repo:example-owner@111/example-repo@222"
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

# ---------------------------------------------------------------------------
# GitHub Actions deployment role
# ---------------------------------------------------------------------------

run "deploy_role_trusts_only_the_main_branch_of_this_repository" {
  command = plan

  assert {
    condition     = data.aws_iam_policy_document.github_deploy_trust.statement[0].actions == toset(["sts:AssumeRoleWithWebIdentity"])
    error_message = "The trust policy must only allow sts:AssumeRoleWithWebIdentity."
  }

  assert {
    condition = (
      length(data.aws_iam_policy_document.github_deploy_trust.statement) == 1 &&
      one(data.aws_iam_policy_document.github_deploy_trust.statement[0].principals).type == "Federated" &&
      one(data.aws_iam_policy_document.github_deploy_trust.statement[0].principals).identifiers == toset(["arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"])
    )
    error_message = "The only trusted principal must be the existing GitHub OIDC provider."
  }

  # Conditions are indexed by variable name and compared as JSON, so the check does not
  # depend on whether Terraform represents the values as a list, a tuple or a set.
  assert {
    condition = (
      length(data.aws_iam_policy_document.github_deploy_trust.statement[0].condition) == 2 &&
      { for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.variable => c }["token.actions.githubusercontent.com:sub"].test == "StringEquals" &&
      jsonencode({ for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.variable => c }["token.actions.githubusercontent.com:sub"].values) == jsonencode(["repo:example-owner@111/example-repo@222:ref:refs/heads/main"])
    )
    error_message = "The subject must match exactly (StringEquals, no wildcard) the repository's main branch."
  }

  assert {
    condition = (
      { for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.variable => c }["token.actions.githubusercontent.com:aud"].test == "StringEquals" &&
      jsonencode({ for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.variable => c }["token.actions.githubusercontent.com:aud"].values) == jsonencode(["sts.amazonaws.com"])
    )
    error_message = "The audience must be sts.amazonaws.com."
  }

  assert {
    condition     = aws_iam_role.github_deploy.name == "sitepulse-production-github-deploy" && aws_iam_role.github_deploy.max_session_duration == 3600
    error_message = "Unexpected role name or session length."
  }

  # No wildcard anywhere in the trust conditions, and only exact-match operators.
  assert {
    condition     = alltrue([for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.test == "StringEquals"])
    error_message = "Every trust condition must use StringEquals (never StringLike or ForAnyValue)."
  }

  assert {
    condition     = !anytrue([for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : anytrue([for v in c.values : strcontains(v, "*") || strcontains(v, "?")])])
    error_message = "No trust condition value may contain a wildcard."
  }

  # The existing, account-wide GitHub provider is the only identity provider that is
  # looked up. (That nothing creates a provider is checked in scripts/tests/run-ssm-deploy-tests.sh.)
  assert {
    condition     = data.aws_iam_openid_connect_provider.github.url == "https://token.actions.githubusercontent.com"
    error_message = "The deployment role must reuse the GitHub OIDC provider."
  }
}

run "deploy_role_can_only_send_one_document_to_one_instance_and_read_results" {
  command = plan

  # These ARNs are computed by AWS at apply time; fix them so the plan can be asserted on.
  override_resource {
    target          = aws_ssm_document.deploy
    override_during = plan
    values = {
      arn = "arn:aws:ssm:eu-west-1:123456789012:document/sitepulse-production-deploy"
    }
  }

  override_resource {
    target          = aws_instance.app
    override_during = plan
    values = {
      arn = "arn:aws:ec2:eu-west-1:123456789012:instance/i-0123456789abcdef0"
    }
  }

  assert {
    condition     = length(data.aws_iam_policy_document.github_deploy.statement) == 3
    error_message = "The deployment policy must have exactly three statements."
  }

  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.github_deploy.statement :
      contains(["ssm:SendCommand", "ssm:GetCommandInvocation"], one(s.actions)) || length(setsubtract(s.actions, ["ssm:SendCommand", "ssm:GetCommandInvocation"])) == 0
    ])
    error_message = "Only ssm:SendCommand and ssm:GetCommandInvocation may be granted."
  }

  assert {
    condition = one([
      for s in data.aws_iam_policy_document.github_deploy.statement : s if s.sid == "SendOnlyTheSitePulseDeployDocument"
    ]).resources == toset(["arn:aws:ssm:eu-west-1:123456789012:document/sitepulse-production-deploy"])
    error_message = "SendCommand must be limited to the SitePulse deploy document (never AWS-RunShellScript)."
  }

  assert {
    condition = one([
      for s in data.aws_iam_policy_document.github_deploy.statement : s if s.sid == "ToTheSitePulseInstanceOnly"
    ]).resources == toset(["arn:aws:ec2:eu-west-1:123456789012:instance/i-0123456789abcdef0"])
    error_message = "SendCommand must be limited to the SitePulse instance."
  }

  assert {
    condition = one([
      for s in data.aws_iam_policy_document.github_deploy.statement : s if s.sid == "ReadCommandStatusAndOutput"
    ]).actions == toset(["ssm:GetCommandInvocation"])
    error_message = "The read statement must grant only ssm:GetCommandInvocation."
  }

  assert {
    condition     = length([for s in data.aws_iam_policy_document.github_deploy.statement : s if contains(s.actions, "*") || anytrue([for a in s.actions : endswith(a, ":*")])]) == 0
    error_message = "No statement may use a wildcard action."
  }

  # The union of all granted actions is exactly these two, no more.
  assert {
    condition     = jsonencode(sort(distinct(flatten([for s in data.aws_iam_policy_document.github_deploy.statement : tolist(s.actions)])))) == jsonencode(["ssm:GetCommandInvocation", "ssm:SendCommand"])
    error_message = "Only ssm:SendCommand and ssm:GetCommandInvocation may be granted."
  }

  # Each SendCommand statement names exactly one resource: one document, one instance.
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.github_deploy.statement : s if contains(s.actions, "ssm:SendCommand")]) == 2 &&
      alltrue([for s in data.aws_iam_policy_document.github_deploy.statement : length(s.resources) == 1 if contains(s.actions, "ssm:SendCommand")])
    )
    error_message = "SendCommand must be granted in exactly two statements, each for a single resource."
  }

  # The only "*" resource is the read-only GetCommandInvocation (AWS offers nothing narrower).
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.github_deploy.statement : s if contains(s.resources, "*")]) == 1 &&
      one([for s in data.aws_iam_policy_document.github_deploy.statement : s if contains(s.resources, "*")]).actions == toset(["ssm:GetCommandInvocation"])
    )
    error_message = "Only ssm:GetCommandInvocation may use a wildcard resource."
  }

  # The shell-anything document is never reachable.
  assert {
    condition     = !anytrue([for s in data.aws_iam_policy_document.github_deploy.statement : anytrue([for r in s.resources : strcontains(lower(r), "runshellscript") || strcontains(lower(r), "document/aws-") || strcontains(lower(r), "document/*")])])
    error_message = "The role must not be allowed to use AWS-RunShellScript or any AWS-owned or wildcard document."
  }
}

run "deploy_document_runs_only_the_deploy_script_with_validated_parameters" {
  command = plan

  assert {
    condition     = aws_ssm_document.deploy.document_type == "Command" && aws_ssm_document.deploy.name == "sitepulse-production-deploy"
    error_message = "The document must be a Command document named sitepulse-production-deploy."
  }

  assert {
    condition     = jsondecode(aws_ssm_document.deploy.content).parameters.ReleaseSha.allowedPattern == "^[0-9a-f]{40}$"
    error_message = "ReleaseSha must be restricted to a full 40-character lowercase SHA."
  }

  assert {
    condition     = jsondecode(aws_ssm_document.deploy.content).parameters.EcrRegistry.allowedPattern == "^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com$"
    error_message = "EcrRegistry must be restricted to an ECR registry host name."
  }

  assert {
    condition     = jsondecode(aws_ssm_document.deploy.content).parameters.Region.allowedPattern == "^[a-z]{2}(-[a-z]+)+-[0-9]+$"
    error_message = "Region must be restricted to a region name."
  }

  assert {
    condition     = length(jsondecode(aws_ssm_document.deploy.content).mainSteps) == 1 && jsondecode(aws_ssm_document.deploy.content).mainSteps[0].action == "aws:runShellScript"
    error_message = "The document must have a single shell step."
  }

  assert {
    condition     = contains(jsondecode(aws_ssm_document.deploy.content).mainSteps[0].inputs.runCommand, "exec bash /opt/sitepulse/scripts/deploy-production.sh \"{{ ReleaseSha }}\" \"{{ Region }}\" \"{{ EcrRegistry }}\"")
    error_message = "The document must run the installed deploy script with its three parameters, quoted."
  }

  assert {
    condition     = jsondecode(aws_ssm_document.deploy.content).mainSteps[0].inputs.timeoutSeconds == "1200"
    error_message = "The deployment must have a hard timeout."
  }

  # Exactly three parameters, and every one of them is pattern-validated.
  assert {
    condition     = jsonencode(sort(keys(jsondecode(aws_ssm_document.deploy.content).parameters))) == jsonencode(["EcrRegistry", "Region", "ReleaseSha"])
    error_message = "The document must take exactly ReleaseSha, Region and EcrRegistry."
  }

  assert {
    condition     = alltrue([for name, p in jsondecode(aws_ssm_document.deploy.content).parameters : can(p.allowedPattern) && length(p.allowedPattern) > 5])
    error_message = "Every document parameter must have an allowedPattern."
  }

  # Exactly three lines run on the host (set, echo, exec the script), and the document is
  # not an AWS-owned name.
  assert {
    condition     = length(jsondecode(aws_ssm_document.deploy.content).mainSteps[0].inputs.runCommand) == 3
    error_message = "The document must run exactly three shell lines."
  }

  assert {
    condition     = !startswith(lower(aws_ssm_document.deploy.name), "aws") && !startswith(lower(aws_ssm_document.deploy.name), "amazon")
    error_message = "The document name must not look like an AWS-owned document."
  }
}

run "deploy_branch_can_be_changed_but_not_wildcarded" {
  command = plan

  variables {
    github_deploy_branch = "release"
  }

  assert {
    condition     = jsonencode({ for c in data.aws_iam_policy_document.github_deploy_trust.statement[0].condition : c.variable => c }["token.actions.githubusercontent.com:sub"].values) == jsonencode(["repo:example-owner@111/example-repo@222:ref:refs/heads/release"])
    error_message = "A configured deploy branch must be reflected in the trust policy."
  }
}

run "wildcard_subject_is_rejected" {
  command = plan

  variables {
    github_oidc_subject_prefix = "repo:example-owner/*"
  }

  expect_failures = [var.github_oidc_subject_prefix]
}

run "wildcard_branch_is_rejected" {
  command = plan

  variables {
    github_deploy_branch = "*"
  }

  expect_failures = [var.github_deploy_branch]
}
