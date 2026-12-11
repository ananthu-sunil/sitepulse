# Credentials are never configured here. Terraform uses the standard AWS
# credential chain (environment variables, AWS_PROFILE, SSO, ...).
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.tags
  }
}
