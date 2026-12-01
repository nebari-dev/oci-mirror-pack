locals {
  # The chart's fullname (chart/templates/_helpers.tpl): the release name when it
  # already contains the chart name, else "<release>-nebari-oci-mirror", cut to 63.
  chart_name = "nebari-oci-mirror"
  fullname = trimsuffix(substr(
    strcontains(var.release, local.chart_name) ? var.release : "${var.release}-${local.chart_name}",
    0, 63
  ), "-")
  service_account = local.fullname

  # The chart's default storage.s3.rootDirectory is /<namespace>/<release>; S3 keys
  # drop the leading slash (Distribution s3-aws/s3.go:1270-1272).
  prefix = "${var.namespace}/${var.release}"

  role_name_prefix = trimsuffix(substr("${var.cluster_name}-${var.release}-oci-mirror", 0, 37), "-")
  bucket_arn       = "arn:aws:s3:::${var.bucket_name}"
}

################################################################################
# Bucket
################################################################################

resource "aws_s3_bucket" "cache" {
  count  = var.create_bucket ? 1 : 0
  bucket = var.bucket_name
  tags   = var.tags
}

resource "aws_s3_bucket_public_access_block" "cache" {
  count  = var.create_bucket ? 1 : 0
  bucket = aws_s3_bucket.cache[0].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "cache" {
  count  = var.create_bucket ? 1 : 0
  bucket = aws_s3_bucket.cache[0].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cache" {
  count  = var.create_bucket ? 1 : 0
  bucket = aws_s3_bucket.cache[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The chart's proxy TTL expires cached data; this rule only cleans up multipart
# uploads left behind when the registry was stopped mid-fetch.
resource "aws_s3_bucket_lifecycle_configuration" "cache" {
  count  = var.create_bucket ? 1 : 0
  bucket = aws_s3_bucket.cache[0].id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

################################################################################
# IAM role for the registry's ServiceAccount (EKS Pod Identity)
################################################################################

# Distribution's documented S3 policy (docs/content/storage-drivers/s3.md at
# v3.1.2), scoped to this release's prefix.
data "aws_iam_policy_document" "s3" {
  statement {
    sid       = "Bucket"
    actions   = ["s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
    resources = [local.bucket_arn]
  }

  statement {
    sid       = "ListPrefix"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = [local.prefix, "${local.prefix}/*"]
    }
  }

  statement {
    sid = "Objects"
    actions = [
      "s3:PutObject",
      "s3:GetObject",
      "s3:DeleteObject",
      "s3:ListMultipartUploadParts",
      "s3:AbortMultipartUpload",
    ]
    resources = ["${local.bucket_arn}/${local.prefix}/*"]
  }
}

# Same module and version NIC's EKS module uses for its Pod Identity roles. It
# writes the trust policy (pods.eks.amazonaws.com: sts:AssumeRole, sts:TagSession).
module "pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.7.0"

  # Used as the IAM role's name_prefix (the module appends "-" and a unique
  # suffix), which IAM limits to 38 characters.
  name = local.role_name_prefix

  attach_custom_policy      = true
  source_policy_documents   = [data.aws_iam_policy_document.s3.json]
  custom_policy_description = "S3 access for the ${local.fullname} OCI mirror cache under s3://${var.bucket_name}/${local.prefix}/"

  associations = {
    registry = {
      cluster_name    = var.cluster_name
      namespace       = var.namespace
      service_account = local.service_account
    }
  }

  tags = var.tags
}
