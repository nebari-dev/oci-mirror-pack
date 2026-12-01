output "bucket" {
  description = "S3 bucket for the cache."
  value       = var.bucket_name
}

output "role_arn" {
  description = "IAM role the registry's ServiceAccount assumes through EKS Pod Identity."
  value       = module.pod_identity.iam_role_arn
}

output "service_account" {
  description = "ServiceAccount the association is for: the chart's fullname."
  value       = "${var.namespace}/${local.service_account}"
}

output "chart_values" {
  description = "Chart values for this storage; merge them into your values file or Argo CD valuesObject."
  value = yamlencode({
    storage = {
      type = "s3"
      s3 = {
        bucket = var.bucket_name
        region = var.region
        auth   = "podIdentity"
        # The prefix the IAM policy allows; the chart's default, made explicit.
        rootDirectory = "/${local.prefix}"
      }
    }
  })
}
