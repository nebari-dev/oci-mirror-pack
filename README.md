# OCI Mirror Pack

A Nebari software pack that runs a read-only, in-cluster pull-through cache of one OCI registry
(by default `ghcr.io`), stored in S3 or on a PVC and served over TLS on port 443. Its first use is
as a conda-forge mirror for [pixi](https://pixi.sh), through conda-forge's OCI copy of its channel
at `ghcr.io/channel-mirrors/conda-forge`: environment installs on any node download packages from
the cluster instead of the internet, and keep working when the mirror is down.

Status: **experimental**. Prerelease charts only.

## Who it's for

- **Tapas**, whose per-person environments are reinstalled on every pod restart.
- **Nebi**, whose server runs `pixi add` and `pixi list`.
- Anything else in the cluster that runs pixi (or another OCI client) against `ghcr.io`.

## What it deploys

One release (chart `nebari-oci-mirror`) creates, in its namespace:

- a Deployment running [CNCF Distribution](https://distribution.github.io/distribution/)
  `registry:3.1.2` (pinned by digest) in proxy mode: exactly one replica, strategy `Recreate`,
  Pod Security `restricted`, no Kubernetes API token. Cached data expires `cache.ttl` after it was
  fetched (default 7 days) and is then deleted;
- a ConfigMap with the registry config (no secrets in it);
- a Service `<fullname>` on port 443 (named `https`), targeting the pod's 5000;
- a cert-manager Certificate `<fullname>-tls` from NIC's `nebari-ca-issuer`;
- a ServiceAccount `<fullname>` (for IRSA or EKS Pod Identity);
- a NetworkPolicy that admits only the namespaces in `callers` and limits egress;
- a PVC `<fullname>-data` when `storage.type: filesystem` and no `existingClaim`.

`<fullname>` is `<release>-nebari-oci-mirror`, or the release name when it already contains
`nebari-oci-mirror`. There is no NebariApp and no user-facing route.

The mirror is read-only: uploads, mounts and deletes through the API answer
`405 UNSUPPORTED`. For installs from a lockfile (`pixi install --frozen`, what Tapas does), it
cannot change what gets installed: pixi checks every package against the sha256 in the
lockfile, so a bad mirror can break such an install but not alter it. A solve (`pixi add`, what
Nebi does) reads `repodata.json` through the mirror; the registry re-checks that tag against the
upstream on every request, but the solve trusts what the mirror serves.

## Prerequisites

- A Nebari cluster deployed by Nebari Infrastructure Core (NIC). NIC provides cert-manager, the
  `nebari-ca-issuer` ClusterIssuer and the `nebari-trust-bundle` ConfigMap in every namespace.
  On another cluster, set `tls.issuer` to an issuer you run and give clients its CA.
- Storage, one of:
  - **S3 on AWS**: a bucket, and an IAM role for the mirror's ServiceAccount (see
    [S3 permissions](#s3-permissions)), through EKS Pod Identity (`auth: podIdentity`) or IRSA
    (`auth: irsa`);
  - **an S3-compatible store** (Hetzner Object Storage, SeaweedFS, ...): a bucket, an endpoint
    and access keys in a Secret (`auth: staticKeys`);
  - **a PVC** (`storage.type: filesystem`): a StorageClass with ReadWriteOnce volumes.
- On EKS, NetworkPolicy is only enforced when the VPC CNI network policy agent is on (NIC #801).
  Without it, the policy renders but nothing is blocked.

## Install

Pick a namespace (`oci-mirror` below) and a release name (`mirror`).

```sh
helm repo add nebari https://raw.githubusercontent.com/nebari-dev/helm-repository/gh-pages/
helm install mirror nebari/nebari-oci-mirror --version 0.1.0-alpha.1 \
  -n oci-mirror --create-namespace -f examples/nebari-values.yaml   # from a checkout, or your own values
# or, from the OCI registry:
helm install mirror oci://quay.io/nebari/charts/nebari-oci-mirror --version 0.1.0-alpha.1 \
  -n oci-mirror --create-namespace -f examples/nebari-values.yaml
```

Charts are listed in the [Nebari chart catalog](https://nebari-dev.github.io/helm-repository/).

With Argo CD, use [`examples/argocd-app.yaml`](examples/argocd-app.yaml).

`examples/nebari-values.yaml` is the AWS case: S3 through Pod Identity, with Tapas's
`javo-apps` namespace and Nebi as callers. For an S3-compatible store:

```yaml
storage:
  type: s3
  s3:
    bucket: oci-mirror-cache
    region: us-east-1                  # required; any value works for S3-compatible stores
    regionEndpoint: https://fsn1.your-objectstorage.com
    forcePathStyle: true
    auth: staticKeys
    existingSecret: oci-mirror-s3      # keys access-key and secret-key
```

For a PVC: `storage: {type: filesystem, filesystem: {size: 50Gi}}`.

The install fails at render time, not at pod start, when `callers` is empty while the
NetworkPolicy is on, or when S3 storage lacks `bucket`, `region`, or (for `staticKeys`)
`existingSecret`.

## Point pixi at the mirror

The mirror's address is `<fullname>.<namespace>.svc`, for example
`mirror-nebari-oci-mirror.oci-mirror.svc`. Clients must use that name: NIC's root CA signs only
names under `svc` and `svc.cluster.local`, never IP addresses. pixi's `oci://` mirrors always use
HTTPS on port 443 and ignore any port you give.

In `.pixi/config.toml` (per project) or `~/.pixi/config.toml`:

```toml
[mirrors]
"https://conda.anaconda.org/conda-forge" = [
  "oci://mirror-nebari-oci-mirror.oci-mirror.svc/channel-mirrors/conda-forge",
  "https://conda.anaconda.org/conda-forge",
]
```

**Keep conda-forge second.** That entry is what makes installs survive the mirror being down,
restarting, or lacking a whole package repository. It does not cover a build ghcr.io has not
copied yet: see [What happens when](#what-happens-when). The chart's NOTES print this block for
your release.

### Trust

pixi trusts only its built-in roots unless told otherwise. Mount NIC's trust bundle and point
`SSL_CERT_FILE` at it (the bundle also holds the public roots, so conda-forge still works):

```yaml
volumes:
  - name: nebari-trust-bundle
    configMap: {name: nebari-trust-bundle}
containers:
  - name: app
    env:
      - {name: SSL_CERT_FILE, value: /etc/nebari/trust/ca-certificates.crt}
    volumeMounts:
      - {name: nebari-trust-bundle, mountPath: /etc/nebari/trust, readOnly: true}
```

Or install the bundle into the image's system store and set `tls-root-certs = "system"` in
pixi's config.

## Values

| Value | Default | Description |
|---|---|---|
| `image.repository` | `docker.io/library/registry` | Registry image. |
| `image.tag` | `3.1.2` | Image tag. |
| `image.digest` | the 3.1.2 index digest | Pins the image; set `tag` to `""` to use the digest alone. |
| `image.pullPolicy` | `IfNotPresent` | |
| `upstream.url` | `https://ghcr.io` | The one registry this release mirrors. A second upstream is a second release. |
| `cache.ttl` | `"168h"` | How long cached data is kept after it was fetched from upstream (a quoted Go duration such as `"24h"`); then Distribution deletes it and the next request fetches it again. `"0"` never expires. See [Bounding storage](#bounding-storage). |
| `storage.type` | `s3` | `s3` or `filesystem`. |
| `storage.s3.bucket` | `""` | Required for S3. |
| `storage.s3.region` | `""` | Required for S3. On AWS without `regionEndpoint` it must be a region aws-sdk-go v1.55.5 knows; newer regions (for example `mx-central-1`) need `regionEndpoint` set to the regional S3 endpoint. |
| `storage.s3.regionEndpoint` | `""` | Endpoint of an S3-compatible store. |
| `storage.s3.forcePathStyle` | `false` | Path-style addressing. Distribution's S3 driver docs say it is required with `regionEndpoint`. |
| `storage.s3.rootDirectory` | `""` (= `/<namespace>/<release>`) | Prefix inside the bucket. Two releases, including in different clusters, must never share one. |
| `storage.s3.auth` | `irsa` | `irsa`, `podIdentity` or `staticKeys`. |
| `storage.s3.existingSecret` | `""` | `staticKeys` only: Secret with keys `access-key` and `secret-key`. |
| `storage.filesystem.size` | `50Gi` | PVC size. |
| `storage.filesystem.storageClassName` | `""` | PVC StorageClass; empty uses the default. |
| `storage.filesystem.existingClaim` | `""` | Use an existing PVC instead of creating one. |
| `tls.issuer.name` | `nebari-ca-issuer` | cert-manager issuer for the serving certificate. |
| `tls.issuer.kind` | `ClusterIssuer` | `ClusterIssuer` or `Issuer`. |
| `callers` | `[]` | Namespaces allowed to reach the mirror: `{namespace, podSelector?}`, where `podSelector` is a LabelSelector (`matchLabels`/`matchExpressions`). At least one is required while the NetworkPolicy is on. |
| `networkPolicy.enabled` | `true` | Render the NetworkPolicy. |
| `networkPolicy.egress.enabled` | `true` | Limit egress (otherwise only ingress is restricted). |
| `networkPolicy.egress.upstreamCIDRs` | `0.0.0.0/0` minus private, link-local and CGNAT ranges | TCP 443 destinations; see [Network policy](#network-policy). |
| `networkPolicy.egress.extra` | `[]` | Egress rules appended verbatim. |
| `serviceAccount.annotations` | `{}` | For IRSA: `eks.amazonaws.com/role-arn`. |
| `resources` | `{}` | Registry container resources. |
| `nodeSelector` | `{}` | |
| `tolerations` | `[]` | |
| `affinity` | `{}` | |

## S3 permissions

[`deploy/aws/`](deploy/aws/) is an OpenTofu configuration that creates all of this on AWS: the
bucket, the role with the policy below (scoped to the release's prefix), and the Pod Identity
association. It prints the matching chart values.

The registry's IAM role (or the keys' user) needs the policy from Distribution's
[S3 driver docs](https://github.com/distribution/distribution/blob/v3.1.2/docs/content/storage-drivers/s3.md):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect": "Allow",
     "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"],
     "Resource": "arn:aws:s3:::BUCKET"},
    {"Effect": "Allow",
     "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject",
                "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"],
     "Resource": "arn:aws:s3:::BUCKET/*"}
  ]
}
```

- **EKS Pod Identity** (`auth: podIdentity`): the cluster needs the EKS Pod Identity Agent
  add-on. The role's trust policy allows the principal `pods.eks.amazonaws.com` the actions
  `sts:AssumeRole` and `sts:TagSession`. Create a Pod Identity association between the role and
  ServiceAccount `<fullname>` in the release namespace. No annotation is needed.
- **IRSA** (`auth: irsa`): the role's trust policy allows `sts:AssumeRoleWithWebIdentity` for the
  cluster's OIDC provider, with the conditions `<provider>:sub` =
  `system:serviceaccount:<namespace>:<fullname>` and `<provider>:aud` = `sts.amazonaws.com`. Set
  `serviceAccount.annotations: {eks.amazonaws.com/role-arn: <role arn>}`.

## Bounding storage

Distribution's proxy TTL bounds the cache on every backend, with nothing to set up: `cache.ttl`
after a blob was fetched from upstream, the registry deletes its data (filesystem or S3) and
logs `Deleting blob`; the next request for it fetches it again. Local hits do not extend the
ttl, so even popular packages are fetched again once per ttl. The schedule lives in
`scheduler-state.json` at the storage root and survives restarts.

A few things expiry does not free, all small or rare: a blob whose entry was lost when the pod
was killed hard within 5 s of fetching it; a blob whose deletion failed (it is not retried); and
manifest bytes, such as each `repodata.json` revision's manifest (about 1 KB). Each new
`repodata.json` revision also brings its data (tens to a couple of hundred MB per subdir),
kept for the ttl like any blob; size a PVC with that in mind.

To reclaim everything, empty the storage location while the registry is stopped; the mirror
refills on demand, and a missing `scheduler-state.json` is fine:

1. With Argo CD, turn off automated sync for the Application first (self-heal would scale the
   Deployment straight back up).
2. `kubectl -n <namespace> scale deploy/<fullname> --replicas=0`
3. S3: delete everything under `<namespace>/<release>/` in the bucket (S3 keys have no leading
   slash). PVC: delete the PVC `<fullname>-data`; the next sync or `helm upgrade` creates an
   empty one.
4. Scale back to 1 (or `helm upgrade`, or turn automated sync back on).

A bucket lifecycle rule is not needed.

## Network policy

The NetworkPolicy admits TCP 5000 (the Service's 443) only from pods in `callers`, and limits
egress to DNS, TCP 443 to `upstreamCIDRs`, the EKS Pod Identity agent (IPv4 and IPv6) when
`auth: podIdentity`, and `extra`. NetworkPolicy cannot name hosts, so the default allows 443 to
`0.0.0.0/0` minus the private, link-local and CGNAT ranges.

- **Narrowing `upstreamCIDRs`**: the list must cover the upstream, the host it redirects blob
  downloads to, and S3. For ghcr.io, blobs come from `pkg-containers.githubusercontent.com`,
  which is in the `web` ranges of GitHub's [meta API](https://api.github.com/meta), **not** the
  `packages` ranges. Narrowing to `packages` alone leaves a mirror that starts but cannot fetch a
  single package.
- **Private endpoints need `extra`**: an STS or S3 VPC interface endpoint with private DNS (IRSA
  calls STS), an S3-compatible store on a private IP, an HTTPS proxy. Otherwise the registry
  cannot reach them.
- The upstream rule is IPv4 only.

## What happens when

- **The mirror is down or restarting**: clients that list conda-forge second retry, then fetch
  from conda-forge. When the mirror is unreachable because a NetworkPolicy drops the traffic (a
  pod outside `callers` that has the mirror configured), each connection waits for a timeout: on
  int-hub-test such an install still succeeded through conda-forge, but took 85 s (installs through
  the mirror took about 20 s). Restarts happen on upgrades, node drains, and certificate
  renewals.
- **A package is missing from `ghcr.io/channel-mirrors/conda-forge`** (its repository does not
  exist there): the registry answers 500, and pixi fetches it from conda-forge, again only with
  conda-forge listed second (tested in CI).
- **A version is late on ghcr.io** (the repository exists, the new build is not there yet):
  the registry answers 404, and pixi 0.83.0 treats a mirror's 404 for a package as final: the install fails,
  even with conda-forge listed second (pixi moves to the next mirror only on a 5xx or a
  connection error). This only bites a lockfile solved against conda.anaconda.org directly, for
  example on a laptop, that pins a build published in the last few hours: a solve through the
  mirror reads ghcr.io's own `repodata.json`, so it only picks builds ghcr.io has. On
  2026-12-01, a conda-forge-pinning build uploaded at 13:33 UTC was still missing from ghcr.io at
  14:58 UTC. Until the copy catches up, relock through the mirror or install without it (tested
  in CI by `late-version`, against a build that exists nowhere: pixi's error names the mirror,
  not conda-forge).
- **ghcr.io is unreachable**: a running mirror keeps serving what it has stored, and resolves tags
  from storage. A mirror that (re)starts during the outage cannot start: Distribution contacts
  the upstream at startup and exits if it cannot. Clients fall back until ghcr.io returns.
- **The certificate is renewed**: cert-manager renews it, and a liveness probe restarts the
  registry onto it within a few minutes (Distribution reads its certificate only at startup).
- **A package is fetched for the first time**: it streams through the mirror and is stored; every
  later request, from any node, is served from storage until it expires (`cache.ttl`).
- **A `repodata.json` revision expires while ghcr.io is down**: the tag still resolves from
  storage, but the expired revision is no longer served, so the request fails. Whether pixi then
  falls back to conda-forge for repodata during a solve has not been tested.

## Known limitations

- **One replica.** A restart means a short outage with client fallback. The TTL schedule
  (`scheduler-state.json`) cannot be shared: two instances on one storage location would
  overwrite each other's, and the PVC is ReadWriteOnce.
- **Open proxy of the upstream.** Any pod the NetworkPolicy admits can pull any public image from
  the upstream through the mirror, filling the cache. There is no repository allowlist in
  Distribution's proxy mode.
- **Not for air-gapped clusters.** Packages missing upstream are only installable through the
  conda-forge fallback.
- **No PyPI.** Distribution cannot proxy PyPI.
- `registry:3.1.2` ships Go dependencies with known HIGH CVEs (mostly denial of service) and no
  newer release yet; see [docs/dependencies.md](docs/dependencies.md).

## Development

See [AGENTS.md](AGENTS.md) for the checks CI runs, and `tests/e2e/` for the kind journeys
(`bash tests/e2e/kind-e2e.sh`, with `STORAGE=filesystem` or `STORAGE=s3`). The design and plan
are in [`docs/superpowers/`](docs/superpowers/); contracts with other components are in
[`docs/architecture/contracts.md`](docs/architecture/contracts.md).
