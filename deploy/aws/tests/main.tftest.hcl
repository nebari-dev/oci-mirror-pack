# Runs with a mocked AWS provider: no credentials, nothing created.
#   tofu init -backend=false && tofu test
mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
  # The provider validates ARN arguments; mocks would otherwise be random strings.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock"
    }
  }
  mock_resource "aws_iam_policy" {
    defaults = {
      arn = "arn:aws:iam::123456789012:policy/mock"
    }
  }
}

variables {
  region       = "us-east-1"
  cluster_name = "int-hub-test"
  bucket_name  = "int-hub-test-oci-mirror"
}

run "defaults" {
  command = plan

  assert {
    condition     = local.service_account == "mirror-nebari-oci-mirror"
    error_message = "service account must match the chart's fullname for release 'mirror'"
  }
  assert {
    condition     = local.prefix == "oci-mirror/mirror"
    error_message = "prefix must be <namespace>/<release> without a leading slash"
  }
  assert {
    condition     = length(aws_s3_bucket.cache) == 1
    error_message = "the bucket is created by default"
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.cache[0].block_public_acls && aws_s3_bucket_public_access_block.cache[0].restrict_public_buckets
    error_message = "public access must be blocked"
  }
  assert {
    condition     = length(module.pod_identity.associations) == 1
    error_message = "one Pod Identity association"
  }
}

run "policy_is_scoped_to_the_release_prefix" {
  command = plan

  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.s3.statement : s.sid != "Objects" || s.resources == toset(["arn:aws:s3:::int-hub-test-oci-mirror/oci-mirror/mirror/*"])
    ])
    error_message = "object actions must be limited to <bucket>/<namespace>/<release>/*"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.s3.statement : s.sid == "ListPrefix" && anytrue([
        for c in s.condition : c.variable == "s3:prefix" && contains(c.values, "oci-mirror/mirror/*")
      ])
    ])
    error_message = "ListBucket must be conditioned on the release prefix"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.s3.statement : s.sid == "Objects" && s.actions == toset(["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"])
    ])
    error_message = "object actions must be Distribution's documented set"
  }
}

run "release_name_containing_the_chart_name" {
  command = plan
  variables {
    namespace = "mirrors"
    release   = "ghcr-nebari-oci-mirror"
  }

  assert {
    condition     = local.service_account == "ghcr-nebari-oci-mirror"
    error_message = "a release name containing the chart name is the fullname as is"
  }
  assert {
    condition     = local.prefix == "mirrors/ghcr-nebari-oci-mirror"
    error_message = "prefix follows namespace and release"
  }
}

run "long_release_name_is_truncated_like_the_chart" {
  command = plan
  variables {
    release = "mirror-for-the-data-science-team-in-region-us-east-1"
  }

  assert {
    condition     = local.service_account == "mirror-for-the-data-science-team-in-region-us-east-1-nebari-oci"
    error_message = "service account must be truncated to 63 characters like the chart's fullname"
  }
  assert {
    condition     = length(local.role_name_prefix) <= 37
    error_message = "the IAM role name prefix must fit IAM's 38-character name_prefix limit"
  }
}

run "existing_bucket" {
  command = plan
  variables {
    create_bucket = false
  }

  assert {
    condition     = length(aws_s3_bucket.cache) == 0
    error_message = "no bucket is created when create_bucket is false"
  }
}
