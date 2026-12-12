# Production deployment from GitHub Actions: an IAM role that GitHub can assume through
# OIDC (no access keys) and that can do exactly one thing, run the SitePulse deploy
# command on the SitePulse instance and read the result.
#
# This is deliberately separate from the role that publishes images to ECR.

locals {
  # Installed on the host by scripts/bootstrap-ec2.sh.
  deploy_script_path = "/opt/sitepulse/scripts/deploy-production.sh"
}

# The GitHub OIDC provider is account-wide and already exists. It is looked up, not
# created, so there is never a duplicate. If this lookup fails, create the provider once
# (url https://token.actions.githubusercontent.com, audience sts.amazonaws.com).
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# ---------------------------------------------------------------------------
# The approved command
# ---------------------------------------------------------------------------
# AWS-RunShellScript would let the caller run ANY command as root on the host, and IAM
# cannot restrict what the command is. This document is the only thing the role may send:
# it runs the deployment script and nothing else, and SSM rejects any parameter that does
# not match its pattern before anything runs on the host (so no shell injection).
resource "aws_ssm_document" "deploy" {
  name            = "${local.name}-deploy"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Deploy one SitePulse release (an immutable commit SHA) by running ${local.deploy_script_path}."

    parameters = {
      ReleaseSha = {
        type           = "String"
        description    = "Full 40-character lowercase commit SHA. The images are tagged with it."
        allowedPattern = "^[0-9a-f]{40}$"
      }
      Region = {
        type           = "String"
        description    = "AWS region of the ECR registry, for example eu-west-1."
        allowedPattern = "^[a-z]{2}(-[a-z]+)+-[0-9]+$"
      }
      EcrRegistry = {
        type           = "String"
        description    = "ECR registry host name: <account-id>.dkr.ecr.<region>.amazonaws.com"
        allowedPattern = "^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com$"
      }
    }

    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "deployRelease"
        inputs = {
          # The script already waits up to two minutes for readiness; this is the hard cap.
          timeoutSeconds = "1200"
          runCommand = [
            "set -eu",
            "echo \"SitePulse deployment: release {{ ReleaseSha }}\"",
            "exec bash ${local.deploy_script_path} \"{{ ReleaseSha }}\" \"{{ Region }}\" \"{{ EcrRegistry }}\"",
          ]
        }
      }
    ]
  })
}

# ---------------------------------------------------------------------------
# The role
# ---------------------------------------------------------------------------

# Only workflow runs of this repository on the deploy branch can assume the role. The
# subject is matched exactly (no wildcards), so pull requests, other branches, tags,
# forks and other repositories cannot.
data "aws_iam_policy_document" "github_deploy_trust" {
  statement {
    sid     = "GitHubActionsOnTheDeployBranchOnly"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_oidc_subject_prefix}:ref:refs/heads/${var.github_deploy_branch}"]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name                 = "${local.name}-github-deploy"
  description          = "GitHub Actions (OIDC): run the SitePulse deploy command on one instance and read its result"
  assume_role_policy   = data.aws_iam_policy_document.github_deploy_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "github_deploy" {
  # SendCommand is authorised against BOTH the document and the instance, so these two
  # statements together mean: only this document, only this instance.
  statement {
    sid       = "SendOnlyTheSitePulseDeployDocument"
    actions   = ["ssm:SendCommand"]
    resources = [aws_ssm_document.deploy.arn]
  }

  statement {
    sid       = "ToTheSitePulseInstanceOnly"
    actions   = ["ssm:SendCommand"]
    resources = [aws_instance.app.arn]
  }

  # Needed to poll the command and read its standard output and error. AWS does not
  # support resource-level permissions for this action, so "*" is the narrowest possible.
  # It is read-only and needs the command ID, which is an unguessable GUID.
  statement {
    sid       = "ReadCommandStatusAndOutput"
    actions   = ["ssm:GetCommandInvocation"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "run-sitepulse-deploy-command"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy.json
}
