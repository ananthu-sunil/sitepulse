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

  # The ARN is only known after apply; give it a value so the resources can be compared exactly.
  override_resource {
    target          = aws_s3_bucket.state
    override_during = plan
    values = {
      arn = "arn:aws:s3:::sitepulse-tfstate-test"
    }
  }

  assert {
    condition     = length(data.aws_iam_policy_document.state.statement) == 1
    error_message = "The policy must contain exactly one statement."
  }

  assert {
    condition     = data.aws_iam_policy_document.state.statement[0].effect == "Deny"
    error_message = "The statement effect must be Deny."
  }

  assert {
    condition     = length(data.aws_iam_policy_document.state.statement[0].principals) == 1 && one(data.aws_iam_policy_document.state.statement[0].principals).type == "*" && one(data.aws_iam_policy_document.state.statement[0].principals).identifiers == toset(["*"])
    error_message = "The principal must be the wildcard (*). It is safe only because the effect is Deny."
  }

  assert {
    condition     = data.aws_iam_policy_document.state.statement[0].actions == toset(["s3:*"]) && try(length(data.aws_iam_policy_document.state.statement[0].not_actions) == 0, true)
    error_message = "The action must be exactly s3:*."
  }

  assert {
    condition     = data.aws_iam_policy_document.state.statement[0].resources == toset(["arn:aws:s3:::sitepulse-tfstate-test", "arn:aws:s3:::sitepulse-tfstate-test/*"]) && try(length(data.aws_iam_policy_document.state.statement[0].not_resources) == 0, true)
    error_message = "The resources must be exactly the bucket ARN and all objects in the bucket."
  }

  assert {
    condition     = length(data.aws_iam_policy_document.state.statement[0].condition) == 1 && one(data.aws_iam_policy_document.state.statement[0].condition).test == "Bool" && one(data.aws_iam_policy_document.state.statement[0].condition).variable == "aws:SecureTransport" && jsonencode(one(data.aws_iam_policy_document.state.statement[0].condition).values) == jsonencode(["false"])
    error_message = "The only condition must be Bool aws:SecureTransport = false."
  }

  # No statement may grant anything: the wildcard principal must never be paired with Allow.
  assert {
    condition     = !anytrue([for s in data.aws_iam_policy_document.state.statement : s.effect == "Allow"])
    error_message = "The bucket policy must not contain an Allow statement (it would risk public access)."
  }

  assert {
    condition     = aws_s3_bucket_policy.state.bucket == aws_s3_bucket.state.id
    error_message = "The policy must be attached to the state bucket."
  }
}
run "bucket_name_rejects_uppercase_letters" {
  command = plan

  variables {
    state_bucket_name = "Sitepulse-State"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_underscores" {
  command = plan

  variables {
    state_bucket_name = "sitepulse_state"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_dots" {
  command = plan

  variables {
    state_bucket_name = "sitepulse.state.bucket"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_too_short_two_characters" {
  command = plan

  variables {
    state_bucket_name = "ab"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_too_long_64_characters" {
  command = plan

  variables {
    state_bucket_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_leading_hyphen" {
  command = plan

  variables {
    state_bucket_name = "-sitepulse-state"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_trailing_hyphen" {
  command = plan

  variables {
    state_bucket_name = "sitepulse-state-"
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

run "bucket_name_rejects_reserved_prefix_xn" {
  command = plan

  variables {
    state_bucket_name = "xn--sitepulse"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_prefix_sthree" {
  command = plan

  variables {
    state_bucket_name = "sthree-sitepulse"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_prefix_amzn_demo" {
  command = plan

  variables {
    state_bucket_name = "amzn-s3-demo-sitepulse"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_suffix_s3alias" {
  command = plan

  variables {
    state_bucket_name = "sitepulse-state-s3alias"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_suffix_ol_s3" {
  command = plan

  variables {
    state_bucket_name = "sitepulse--ol-s3"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_suffix_x_s3" {
  command = plan

  variables {
    state_bucket_name = "sitepulse--x-s3"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_rejects_reserved_suffix_mrap" {
  command = plan

  variables {
    state_bucket_name = "sitepulse.mrap"
  }

  expect_failures = [var.state_bucket_name]
}

run "bucket_name_accepts_minimum_length_3" {
  command = plan

  variables {
    state_bucket_name = "abc"
  }

  assert {
    condition     = aws_s3_bucket.state.bucket == "abc"
    error_message = "A valid bucket name must be accepted unchanged."
  }
}

run "bucket_name_accepts_maximum_length_63" {
  command = plan

  variables {
    state_bucket_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }

  assert {
    condition     = aws_s3_bucket.state.bucket == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    error_message = "A valid bucket name must be accepted unchanged."
  }
}

run "bucket_name_accepts_digits_and_single_hyphens" {
  command = plan

  variables {
    state_bucket_name = "1-sitepulse-tfstate-2"
  }

  assert {
    condition     = aws_s3_bucket.state.bucket == "1-sitepulse-tfstate-2"
    error_message = "A valid bucket name must be accepted unchanged."
  }
}

run "bucket_name_accepts_realistic" {
  command = plan

  variables {
    state_bucket_name = "sitepulse-tfstate-a1b2c3d4"
  }

  assert {
    condition     = aws_s3_bucket.state.bucket == "sitepulse-tfstate-a1b2c3d4"
    error_message = "A valid bucket name must be accepted unchanged."
  }
}

run "region_rejects_uppercase" {
  command = plan

  variables {
    aws_region = "AP-SOUTH-2"
  }

  expect_failures = [var.aws_region]
}

run "region_rejects_missing_number" {
  command = plan

  variables {
    aws_region = "ap-south"
  }

  expect_failures = [var.aws_region]
}

run "region_rejects_placeholder" {
  command = plan

  variables {
    aws_region = "REPLACE-WITH-YOUR-REGION"
  }

  expect_failures = [var.aws_region]
}

run "region_rejects_empty" {
  command = plan

  variables {
    aws_region = ""
  }

  expect_failures = [var.aws_region]
}

run "region_rejects_free_text" {
  command = plan

  variables {
    aws_region = "mumbai"
  }

  expect_failures = [var.aws_region]
}

run "region_accepts_other_valid_regions" {
  command = plan

  variables {
    aws_region = "eu-west-1"
  }

  assert {
    condition     = var.aws_region == "eu-west-1"
    error_message = "A valid region must be accepted."
  }
}
