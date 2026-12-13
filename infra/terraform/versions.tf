terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Remote state in S3 with native locking (use_lockfile needs Terraform 1.10+).
  # The settings are not hardcoded; pass them with: terraform init -backend-config=backend.hcl
  # (copy backend.hcl.example to backend.hcl, which is git-ignored).
  backend "s3" {}
}
