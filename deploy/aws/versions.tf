terraform {
  # OpenTofu floor as NIC's EKS module (nebari-dev/eks-cluster 0.11.0).
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Pinned for this root module: a release at least 14 days old when adopted
      # (6.72.0, 2026-11-04). eks-pod-identity 2.7.0 needs >= 6.28.
      version = "~> 6.72.0"
    }
  }

  # State is local by default. For a shared deployment, add a backend here, for
  # example the S3 backend NIC uses for the cluster (see README.md).
}

provider "aws" {
  region = var.region
}
