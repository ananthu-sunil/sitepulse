# ---------------------------------------------------------------------------
# General
# ---------------------------------------------------------------------------

variable "aws_region" {
  description = "AWS region to deploy into, for example eu-west-1. Required: no region is assumed."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", var.aws_region))
    error_message = "aws_region must look like an AWS region name, for example eu-west-1."
  }
}

variable "project_name" {
  description = "Project name. Used as a prefix for resource names."
  type        = string
  default     = "sitepulse"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.project_name)) && length(var.project_name) <= 20
    error_message = "project_name must be lowercase letters, digits and single hyphens, start with a letter, and be at most 20 characters."
  }
}

variable "environment" {
  description = "Environment name, for example production. Used in resource names and tags."
  type        = string
  default     = "production"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.environment)) && length(var.environment) <= 20
    error_message = "environment must be lowercase letters, digits and single hyphens, start with a letter, and be at most 20 characters."
  }
}

variable "tags" {
  description = "Extra tags added to every resource, for example an owner or cost-centre tag."
  type        = map(string)
  default     = {}
}

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "CIDR block of the VPC. Must be between /16 and /20; it is split into three /24-sized subnets."
  type        = string
  default     = "10.20.0.0/16"

  validation {
    condition = (
      can(cidrnetmask(var.vpc_cidr)) &&
      tonumber(split("/", var.vpc_cidr)[1]) >= 16 &&
      tonumber(split("/", var.vpc_cidr)[1]) <= 20
    )
    error_message = "vpc_cidr must be a valid IPv4 CIDR with a prefix length between /16 and /20."
  }
}

variable "allowed_app_cidrs" {
  description = <<-EOT
    IPv4 CIDR ranges allowed to reach the application on port 8080, for example
    ["203.0.113.10/32"] for a single address. The default is empty, which means
    nobody can reach the application. 0.0.0.0/0 opens it to the whole internet.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.allowed_app_cidrs : can(cidrnetmask(cidr))])
    error_message = "Every entry in allowed_app_cidrs must be a valid IPv4 CIDR, for example 203.0.113.10/32."
  }
}

# ---------------------------------------------------------------------------
# GitHub Actions deployment role
# ---------------------------------------------------------------------------

variable "github_oidc_subject_prefix" {
  description = <<-EOT
    The repository part of the GitHub OIDC "sub" claim that may assume the deployment
    role. It must match what GitHub puts in the token. For a repository that uses
    immutable subjects it contains the owner and repository IDs, for example
    "repo:my-owner@123456/my-repo@789012". Find yours with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub
    and use the value of "sub_claim_prefix". For a repository without that setting
    it is simply "repo:<owner>/<repo>".
  EOT
  type        = string

  validation {
    condition     = can(regex("^repo:[A-Za-z0-9._-]+(@[0-9]+)?/[A-Za-z0-9._-]+(@[0-9]+)?$", var.github_oidc_subject_prefix))
    error_message = "github_oidc_subject_prefix must look like repo:<owner>/<repo> or repo:<owner>@<id>/<repo>@<id>, with no wildcards."
  }
}

variable "github_deploy_branch" {
  description = "The only branch whose workflow runs may assume the deployment role."
  type        = string
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]+$", var.github_deploy_branch))
    error_message = "github_deploy_branch must be a plain branch name without wildcards."
  }
}

# ---------------------------------------------------------------------------
# EC2
# ---------------------------------------------------------------------------

variable "instance_type" {
  description = "EC2 instance type. Must support x86_64: the CI pipeline builds x86_64 images."
  type        = string
  default     = "t3.small"
}

variable "root_volume_size_gb" {
  description = "Size of the encrypted gp3 root volume in GiB. It stores the OS and Docker images."
  type        = number
  default     = 20

  validation {
    condition     = var.root_volume_size_gb >= 8 && var.root_volume_size_gb <= 200
    error_message = "root_volume_size_gb must be between 8 and 200."
  }
}

variable "database_url_parameter_name" {
  description = <<-EOT
    Name of the SSM SecureString parameter that holds the full database URL. The
    instance may read only this parameter. It must match DATABASE_URL_PARAMETER
    in scripts/lib/sitepulse-secret.sh. Terraform never creates or reads it.
  EOT
  type        = string
  default     = "/sitepulse/production/database-url"

  validation {
    condition     = can(regex("^/[A-Za-z0-9_.\\-/]+$", var.database_url_parameter_name))
    error_message = "database_url_parameter_name must start with / and contain only letters, digits and _ . - /"
  }
}

# ---------------------------------------------------------------------------
# RDS
# ---------------------------------------------------------------------------

variable "db_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_engine_version" {
  description = "PostgreSQL version. A major version such as 17 lets RDS pick the current minor release; minor upgrades then apply automatically. CI tests against the same major version (see the README)."
  type        = string
  default     = "17"
}

variable "db_name" {
  description = "Name of the initial database. The URL stored in Parameter Store must use this name."
  type        = string
  default     = "sitepulse"

  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9_]{0,62}$", var.db_name))
    error_message = "db_name must start with a letter and contain only letters, digits and underscores (max 63 characters)."
  }
}

variable "db_username" {
  description = "Master username. Only the username is configured here; RDS generates and manages the password."
  type        = string
  default     = "sitepulse"

  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9_]{0,62}$", var.db_username)) && !contains(["admin", "rdsadmin"], lower(var.db_username))
    error_message = "db_username must start with a letter, contain only letters, digits and underscores, and must not be a reserved name such as admin."
  }
}

variable "db_allocated_storage_gb" {
  description = "Allocated gp3 storage in GiB."
  type        = number
  default     = 20

  validation {
    condition     = var.db_allocated_storage_gb >= 20 && var.db_allocated_storage_gb <= 1000
    error_message = "db_allocated_storage_gb must be between 20 and 1000."
  }
}

variable "db_backup_retention_days" {
  description = "Days to keep automated backups (0 disables backups and point-in-time recovery)."
  type        = number
  default     = 7

  validation {
    condition     = var.db_backup_retention_days >= 0 && var.db_backup_retention_days <= 35
    error_message = "db_backup_retention_days must be between 0 and 35."
  }
}

variable "db_deletion_protection" {
  description = "Block deletion of the database through the API. Set to false before terraform destroy."
  type        = bool
  default     = true
}

variable "db_skip_final_snapshot" {
  description = "Skip the final snapshot when the database is deleted. Keep false to retain your data."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Observability (CloudWatch)
# ---------------------------------------------------------------------------

variable "log_retention_days" {
  description = "How long CloudWatch keeps container logs. Storage is billed per GB-month, so shorter is cheaper."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be one of the retention periods CloudWatch Logs supports (for example 7, 14, 30, 90)."
  }
}

variable "alert_email" {
  description = <<-EOT
    Email address that receives CloudWatch alarm notifications. Leave empty to create
    the alarms and the SNS topic without an email subscription. AWS sends a confirmation
    email to this address and nothing is delivered until the link in it is clicked.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.alert_email == "" || can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.alert_email))
    error_message = "alert_email must be empty or a valid email address."
  }
}

variable "alarm_cpu_threshold_percent" {
  description = "CPU utilization (percent) above which the EC2 and RDS CPU alarms fire. Both alarms require 15 minutes (three 5-minute periods) above it."
  type        = number
  default     = 80

  validation {
    condition     = var.alarm_cpu_threshold_percent > 0 && var.alarm_cpu_threshold_percent <= 100
    error_message = "alarm_cpu_threshold_percent must be between 1 and 100."
  }
}

variable "rds_free_storage_alarm_gib" {
  description = "The RDS free-storage alarm fires when free space stays below this many GiB."
  type        = number
  default     = 2

  validation {
    condition     = var.rds_free_storage_alarm_gib > 0
    error_message = "rds_free_storage_alarm_gib must be greater than 0."
  }
}
