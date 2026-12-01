# Dependencies

Pinned third-party versions this pack runs or tests with, and the advisory check done when each was adopted. Nebari packs pin versions and check advisories; Tapas requires a version to be at least 14 days old before adoption.

## Runtime

### CNCF Distribution `registry:3.1.2`

- **Image:** `docker.io/library/registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c` (multi-arch index; Alpine 3.24 base)
- **Released:** 2026-09-24 (distribution/distribution v3.1.2). Older than 14 days at adoption.
- **Adopted:** 2026-11-30
- **GitHub advisories (distribution/distribution):** every published advisory is fixed at or before 3.1.2 (latest: GHSA-685w-q87j-wqw3, fixed in 3.1.2).
- **Image scan** (trivy 0.69.3, HIGH and CRITICAL, 2026-11-30): Alpine packages: 0. The `registry` Go binary: 8 HIGH, 0 CRITICAL (7 rows below; CVE-2026-78669 is reported for both golang.org/x/net and stdlib), all in Go dependencies with fixes upstream but no Distribution release that ships them yet:

| ID | Package | Installed | Fixed | Summary |
|---|---|---|---|---|
| CVE-2026-116587 | github.com/go-jose/go-jose/v4 | v4.1.4 | 4.1.6 | DoS via crafted RSA parameters in JWKs |
| CVE-2026-63209 | github.com/klauspost/compress | v1.18.4 | 1.18.7 | DoS via integer overflow |
| CVE-2026-78661 | golang.org/x/net | v0.59.0 | 0.62.0 | DoS via crafted HTML input (x/net/html) |
| CVE-2026-78669 | golang.org/x/net, stdlib | v0.59.0, 1.26.8 | 0.60.0, 1.26.9 | HTTP/2 DoS via excessive SETTINGS frames |
| CVE-2026-111943 | stdlib | 1.26.8 | 1.26.10 | crypto/x509: man-in-the-middle via untrusted intermediate certificates |
| CVE-2026-78667 | stdlib | 1.26.8 | 1.26.9 | net/http DoS via crafted Range headers |
| CVE-2026-97031 | stdlib | 1.26.8 | 1.26.9 | crypto/tls DoS via ECH outer extension references |

  Exposure in this pack: once the NetworkPolicy lands (plan Slice 4) the server is reachable only from namespaces in `callers`; before that, from anywhere in the cluster. Its only outbound TLS is to the upstream. The DoS findings could take the mirror down, which clients survive by falling back to conda-forge. The x509 finding concerns the registry's TLS to the upstream; a forged upstream could serve wrong bytes, but pixi verifies every package against the lockfile sha256 and the registry checks blob digests, so it could break installs, not change them. Re-check when Distribution releases 3.1.3 or later.

## Test only

- **SeaweedFS** `docker.io/chrislusf/seaweedfs:4.53@sha256:ccad23e18639c8b98cee17e7100b95830a06077b56d8e5b006d6dcf8ec5e94a0` (released 2026-11-08): the S3-compatible store for the kind journeys. Chosen over MinIO, whose community images were not checked further, because it runs as one `weed server -s3` pod and Distribution's S3 driver works against it (checked locally: pull-through, stored data, and re-fetch after the data object is deleted). It binds to its first interface unless given `-ip.bind=0.0.0.0`.
- **aws-cli** `docker.io/amazon/aws-cli:2.40.3@sha256:33a16c53ea442e918b58df67301ad76a8fb57082c39f7e78753b898c3f3e87c2` (2026-11-13): the S3 client the journeys use to list and delete objects. SeaweedFS omits `KeyCount` for an empty prefix, so the journeys count `Contents`.
- **cert-manager v1.17.2, trust-manager v0.22.1** (NIC's pins), images by digest in `tests/e2e/kind-e2e.sh`.
- **pixi** `ghcr.io/prefix-dev/pixi:0.83.0-trixie-slim@sha256:e68dfe75...a95` (the one Tapas uses), **curl** `docker.io/curlimages/curl:8.17.0@sha256:935d9100...ff40`.
- **openssl** `docker.io/alpine/openssl:3.5.4@sha256:42c7389ef077aed0eb4e96d0abbd094083d701bbaff1313073b061c0c9cd8278` (published 2026-01-24): the TLS client the `cert-renewal` journey uses to read the served certificate's serial. Test-only, talks only to the in-cluster mirror. Newer patch releases exist (3.5.8, 2026-09-26); bump when the e2e images are next refreshed.

## OpenTofu (deploy/aws)

Advisory check: GitHub security advisories of each project, 2026-12-01.

- **hashicorp/aws** `~> 6.72.0` (6.72.0 released 2026-11-04), locked in `deploy/aws/.terraform.lock.hcl` for linux and darwin, amd64 and arm64. Advisories (hashicorp/terraform-provider-aws): none published.
- **terraform-aws-modules/eks-pod-identity/aws** `2.7.0` (released 2026-01-08), the version NIC's EKS module (`nebari-dev/eks-cluster` 0.11.0) uses; it requires aws `>= 6.28`. Advisories: none published.
- **OpenTofu** 1.13.9 in CI (released 2026-11-05). Advisories: five published (GHSA-vxp5-g6gx-r4j2, GHSA-q7j3-v8qv-22vq high, GHSA-22w5-2fxg-vrwx, GHSA-pxh5-6rrc-8rjv, GHSA-wcmj-x466-56mm), all fixed in 1.11.14 / 1.12.6 or earlier; 1.13.9 is not affected. The README recommends 1.12.6 or later.
- **opentofu/setup-opentofu** v2.0.2 (released 2026-06-29), pinned by commit `a1320f8`. Advisories: none published.
