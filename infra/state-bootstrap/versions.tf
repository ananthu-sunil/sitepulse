# Same constraints as ../terraform so one Terraform and provider version works for both.
terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # No backend block on purpose: this configuration uses the default LOCAL backend.
  # See README.md ("Why local state").
}