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
}

variable "create_bucket" {
  description = "Create the bucket. Set false to use an existing bucket (this config then only scopes the policy to it)."
  type        = bool
  default     = true
}

variable "namespace" {
  description = "Kubernetes namespace the chart is installed in."
  type        = string
  default     = "oci-mirror"
}

variable "release" {
  description = "Helm release (or Argo CD Application) name of the chart."
  type        = string
  default     = "mirror"
}

variable "tags" {
  description = "Tags for every resource."
  type        = map(string)
  default     = {}
}
