# Offline tests: the AWS provider is mocked, so no credentials are needed and no AWS API is called.
mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  # The tests assert on the document's inputs; the mocked output only has to be valid JSON.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  state_bucket_name = "sitepulse-tfstate-test"
}

run "bucket_is_private_encrypted_versioned_and_protected" {
  command = plan

  assert {
    condition     = aws_s3_bucket.state.bucket == "sitepulse-tfstate-test" && aws_s3_bucket.state.force_destroy == false
    error_message = "The bucket must use the supplied name and must not allow force_destroy."
  }

  assert {
    condition     = aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be enabled."
  }

  assert {
    condition     = one(aws_s3_bucket_server_side_encryption_configuration.state.rule).apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"
    error_message = "Encryption must be SSE-S3 (AES256)."
  }

  assert {
    condition     = aws_s3_bucket_public_access_block.state.block_public_acls && aws_s3_bucket_public_access_block.state.block_public_policy && aws_s3_bucket_public_access_block.state.ignore_public_acls && aws_s3_bucket_public_access_block.state.restrict_public_buckets
    error_message = "All four Block Public Access settings must be enabled."
  }

  assert {
    condition     = one(aws_s3_bucket_ownership_controls.state.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "Object ownership must be BucketOwnerEnforced."
  }

  assert {
    condition     = var.aws_region == "ap-south-2"
    error_message = "The region must default to ap-south-2."
  }
}

run "bucket_policy_denies_insecure_transport_only" {
  command = plan

  assert {
    condition     = length(data.aws_iam_policy_document.state.statement) == 1 && data.aws_iam_policy_document.state.statement[0].effect == "Deny" && data.aws_iam_policy_document.state.statement[0].actions == toset(["s3:*"])
    error_message = "The policy must be a single Deny statement."
  }

  assert {
    condition     = one(data.aws_iam_policy_document.state.statement[0].condition).test == "Bool" && one(data.aws_iam_policy_document.state.statement[0].condition).variable == "aws:SecureTransport" && jsonencode(one(data.aws_iam_policy_document.state.statement[0].condition).values) == jsonencode(["false"])
    error_message = "The Deny must apply when aws:SecureTransport is false."
  }
}

run "bucket_name_is_required_and_validated" {
  command = plan

  variables {
    state_bucket_name = "Not_Valid"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_double_hyphen" {
  command = plan

  variables {
    state_bucket_name = "sitepulse--state"
  }

  expect_failures = [var.state_bucket_name]
}