# OCI Mirror Pack

A Nebari software pack that runs a read-only, in-cluster pull-through cache of one OCI registry
(by default `ghcr.io`), stored in S3 or on a PVC and served over TLS on port 443. Its first use is
as a conda-forge mirror for pixi, through conda-forge's OCI copy at
`ghcr.io/channel-mirrors/conda-forge`.

Status: experimental, under construction. The install guide arrives with the first release.
Design: [`docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md`](docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md).
