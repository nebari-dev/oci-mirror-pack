variable "region" {
  description = "AWS region of the EKS cluster and the bucket."
  type        = string
}

variable "cluster_name" {
  description = "Name of the EKS cluster (NIC's project_name) the mirror runs in."
  type        = string
}

variable "bucket_name" {
  description = "S3 bucket for the cache. Created unless create_bucket is false."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be a valid S3 bucket name: 3-63 lowercase letters, digits, dots and hyphens."
  }
}

variable "create_bucket" {
  description = "Create the bucket. Set false to use an existing bucket (this config then only scopes the policy to it)."
  type        = bool
  default     = true
}

# No defaults: these must match where the chart is installed, or the role is bound
# to a ServiceAccount that does not exist (examples/argocd-app.yaml uses release
# "oci-mirror", the Helm example in the README uses "mirror").
variable "namespace" {
  description = "Kubernetes namespace the chart is installed in."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", var.namespace))
    error_message = "namespace must be a DNS-1123 label (lowercase letters, digits, hyphens; at most 63)."
  }
}

variable "release" {
  description = "Helm release name of the chart (with Argo CD: the Application name, unless spec.source.helm.releaseName is set)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,51}[a-z0-9])?$", var.release))
    error_message = "release must be a valid Helm release name (lowercase letters, digits, hyphens; at most 53)."
  }
}

variable "tags" {
  description = "Tags for every resource."
  type        = map(string)
  default     = {}
}
