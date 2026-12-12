variable "state_bucket_name" {
  description = "Name of the S3 bucket that will hold the SitePulse Terraform state. Required. S3 bucket names are global across all AWS accounts, so choose a name nobody else has, for example sitepulse-tfstate-<something-unique>."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.state_bucket_name)) && !can(regex("--|^xn--|^sthree-|^amzn-s3-demo-|-s3alias$|--ol-s3$|\\.mrap$|--x-s3$", var.state_bucket_name))
    error_message = "state_bucket_name must be 3 to 63 characters of lowercase letters, digits and hyphens, start and end with a letter or digit, and must not contain \"--\" or use a prefix or suffix reserved by S3. Dots are rejected on purpose: they break HTTPS certificate matching for the bucket."
  }
}

variable "aws_region" {
  description = "Region of the state bucket. The SitePulse infrastructure runs in ap-south-2."
  type        = string
  default     = "ap-south-2"

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.aws_region))
    error_message = "aws_region must look like ap-south-2."
  }
}

variable "project_name" {
  description = "Project tag value."
  type        = string
  default     = "sitepulse"
}

variable "tags" {
  description = "Extra tags added to the bucket."
  type        = map(string)
  default     = {}
}