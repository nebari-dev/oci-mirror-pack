# AWS prerequisites (OpenTofu)

This OpenTofu configuration creates what the chart needs on AWS to keep its cache in S3 through
EKS Pod Identity, on a Nebari cluster deployed by NIC (EKS):

- an S3 bucket for the cache (private: public access blocked, bucket-owner-enforced ownership,
  default encryption, a policy denying requests without TLS; a lifecycle rule aborts multipart
  uploads left incomplete for a day), or nothing, if you use an existing bucket;
- an IAM role with Distribution's S3 policy: reads, writes and deletes limited to this release's
  prefix in the bucket (`<namespace>/<release>/`), and the bucket-level actions Distribution
  documents (listing included, see [Existing bucket](#existing-bucket));
- an EKS Pod Identity association binding that role to the chart's ServiceAccount
  (`<release>-nebari-oci-mirror` in `<namespace>`).

It does not install the chart (Argo CD or Helm does that; see the [main README](../../README.md))
and does not install the EKS Pod Identity Agent add-on: NIC's EKS module
(`nebari-dev/eks-cluster`) already installs it.

Expiry of cached data needs no bucket rule: the chart's proxy TTL deletes it.

## Prerequisites

- [OpenTofu](https://opentofu.org) 1.9 or later; 1.12.6 or later recommended (earlier versions have
  published advisories, see `docs/dependencies.md`). CI uses 1.13.9.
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

`namespace` and `release` have no defaults and must match where you install the chart: they decide
the ServiceAccount the role is bound to and the bucket prefix it may use. If you install with
Argo CD, `release` is the Application name (`oci-mirror` in
[examples/argocd-app.yaml](../../examples/argocd-app.yaml)) unless `spec.source.helm.releaseName`
is set, and `namespace` is its destination namespace. A mismatch shows up only at runtime, as S3
AccessDenied in the registry's log.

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
    "rootDirectory": "/<namespace>/<release>"
  "type": "s3"
```

Merge that into your values file or the Argo CD Application's `valuesObject`, together with
`callers`. `rootDirectory` is the chart's default, made explicit: the policy only allows that
prefix, so do not change it.

`tofu output role_arn` and `tofu output service_account` show what was bound, for checking with
`aws eks list-pod-identity-associations --cluster-name <cluster>`.

## Existing bucket

Set `create_bucket = false` and `bucket_name` to the bucket. Only the role, its policy and the
association are created; the bucket's own settings are left as they are. Add a lifecycle rule
that aborts incomplete multipart uploads (a registry stopped mid-fetch leaves them behind), and
consider the TLS-only bucket policy this configuration would otherwise create.

Several releases (or clusters) can share one bucket: each release's role can only read, write or
delete objects under its own `<namespace>/<release>/` prefix. It can list key names across the
whole bucket, and see other releases' in-progress multipart uploads: `s3:ListBucket` and
`s3:ListBucketMultipartUploads` are granted on the bucket without a prefix condition, as in
Distribution's documented policy. A prefix condition on `s3:ListBucket` would also break the
cache: S3 answers a GET for a missing key with 404 only when the caller may list the bucket,
and that request carries no prefix for a condition to match, so every cache miss would become a
403. Two clusters sharing a bucket must not use the same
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
nothing created) and checks: the ServiceAccount name (the chart's fullname rule, including
truncation to 63 characters and trimming a trailing `-`), what the Pod Identity association
binds, the S3 policy document's statements (object actions limited to the prefix, unconditioned
`ListBucket`), the TLS-only bucket policy document, all four public access blocks, the IAM
name-prefix length, input validation, and the existing-bucket mode. Mocks cannot render policy
JSON, so they do not show that the policy document reaches the role, and nothing here talks to
AWS: the first real `tofu apply` is the check for that.

```sh
tofu init -backend=false
tofu test
```

CI runs `tofu fmt -check`, `tofu validate` and `tofu test` (`.github/workflows/lint.yaml`).
