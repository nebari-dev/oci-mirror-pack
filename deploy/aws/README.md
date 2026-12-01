# AWS prerequisites (OpenTofu)

This OpenTofu configuration creates what the chart needs on AWS to keep its cache in S3 through
EKS Pod Identity, on a Nebari cluster deployed by NIC (EKS):

- an S3 bucket for the cache (private: public access blocked, bucket-owner-enforced ownership,
  default encryption; a lifecycle rule aborts multipart uploads left incomplete for a day), or
  nothing, if you use an existing bucket;
- an IAM role with Distribution's S3 policy, scoped to this release's prefix in the bucket
  (`<namespace>/<release>/`);
- an EKS Pod Identity association binding that role to the chart's ServiceAccount
  (`<release>-nebari-oci-mirror` in `<namespace>`).

It does not install the chart (Argo CD or Helm does that; see the [main README](../../README.md))
and does not install the EKS Pod Identity Agent add-on: NIC's EKS module
(`nebari-dev/eks-cluster`) already installs it.

Expiry of cached data needs no bucket rule: the chart's proxy TTL deletes it.

## Prerequisites

- [OpenTofu](https://opentofu.org) 1.9 or later (CI uses 1.13.9).
- AWS credentials for the account that runs the cluster, allowed to create S3 buckets, IAM roles
  and policies, and EKS Pod Identity associations (`aws sts get-caller-identity` should show the
  account).
- The EKS cluster exists and has the `eks-pod-identity-agent` add-on:

  ```sh
  aws eks describe-addon --cluster-name <cluster> --addon-name eks-pod-identity-agent \
    --query addon.status
  ```

## Use

```sh
cd deploy/aws
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars     # region, cluster_name, bucket_name, namespace, release
tofu init
tofu plan
tofu apply
```

`namespace` and `release` must match where you install the chart: they decide the ServiceAccount
the role is bound to and the bucket prefix it may use. If you install with Argo CD, `release` is
the Application name (`oci-mirror` in [examples/argocd-app.yaml](../../examples/argocd-app.yaml);
set `release = "oci-mirror"` then) and `namespace` its destination namespace.

Then put the outputs into the chart's values:

```sh
tofu output -raw chart_values
```

prints

```yaml
"storage":
  "s3":
    "auth": "podIdentity"
    "bucket": "<bucket_name>"
    "region": "<region>"
  "type": "s3"
```

Merge that into your values file or the Argo CD Application's `valuesObject`, together with
`callers`. Leave `storage.s3.rootDirectory` at its default (`/<namespace>/<release>`): the
policy only allows that prefix.

`tofu output role_arn` and `tofu output service_account` show what was bound, for checking with
`aws eks list-pod-identity-associations --cluster-name <cluster>`.

## Existing bucket

Set `create_bucket = false` and `bucket_name` to the bucket. Only the role, its policy and the
association are created; the bucket's own settings are left as they are. Several releases (or
clusters) can share one bucket: each release's role can only read, write or list objects under its own
`<namespace>/<release>/` prefix (it can still see the names of other releases' in-progress
multipart uploads: `s3:ListBucketMultipartUploads` is granted on the bucket, as Distribution's
policy requires). Two clusters sharing a bucket must not use the same
namespace and release names.

## State

State is local (`terraform.tfstate`, gitignored) unless you add a backend. For anything shared,
add one to `versions.tf`, for example the S3 backend:

```hcl
terraform {
  backend "s3" {
    bucket = "<state bucket>"
    key    = "oci-mirror/<cluster>.tfstate"
    region = "<region>"
  }
}
```

and run `tofu init -migrate-state`.

## Removing

Uninstall the chart first, then `tofu destroy`. If this configuration created the bucket and it
still holds cached data, empty it first (the cache is rebuilt on demand if the mirror comes
back):

```sh
aws s3 rm s3://<bucket_name>/<namespace>/<release>/ --recursive
tofu destroy
```

## Tests

`tests/main.tftest.hcl` plans the configuration against a mocked AWS provider (no credentials,
nothing created) and checks the ServiceAccount name (the chart's fullname rule, including
truncation to 63 characters), the policy's prefix scoping, the IAM name length limit, and the
existing-bucket mode:

```sh
tofu init -backend=false
tofu test
```

CI runs `tofu fmt -check`, `tofu validate` and `tofu test` (`.github/workflows/lint.yaml`).
