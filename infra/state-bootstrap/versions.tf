# Same minimum Terraform version (>= 1.10.0) and provider constraint as ../terraform, so one
# Terraform and provider version works for both roots. Keep the two versions.tf files in step.
terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # No backend block on purpose: this configuration uses the default LOCAL backend.
  # See README.md ("Why local state").
}