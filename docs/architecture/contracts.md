# Contracts

Interfaces this pack promises to others, or depends on from others. One row per contract. Changing a contract updates this file in the same PR.

Status is `new`, `changed`, `unchanged` or `unchanged (implicit)` (a contract nobody wrote down, pinned by a version or a test).

| Contract | Status | Owner | Consumers | Verified by | Notes |
|---|---|---|---|---|---|
| NIC in-cluster CA | unchanged | nebari-infrastructure-core | this pack (Certificate issuer), clients (trust) | `git -C <nebari-infrastructure-core> grep -n "nebari-ca-issuer\|nebari-trust-bundle" origin/main -- docs/internal-certificates.md pkg/argocd/templates/manifests/security` | ClusterIssuer `nebari-ca-issuer` signs with the cluster root on every `certificate.type`; ConfigMap `nebari-trust-bundle`, key `ca-certificates.crt`, is projected into every namespace by trust-manager. The root's name constraints permit only names under `svc` and `svc.cluster.local` (plus the domain on `selfsigned`) and no IP SANs, so clients must address the mirror by its `.svc` name. Documented in NIC `docs/internal-certificates.md`. |
| Distribution 5xx fallback | unchanged (implicit) | distribution/distribution, prefix-dev/pixi | this pack's fallback promise to clients | e2e case `missing-upstream` (from Slice 2) | Distribution v3.1.2 in proxy mode answers 500 for content the upstream lacks, and pixi 0.83.0 then tries the next mirror in its list. Harbor answered 403 instead, and pixi treats 403 as final. A Distribution or pixi upgrade can change this silently; the e2e case pins it. |
| Upstream layout | unchanged (implicit) | conda-forge infra | pixi clients through the mirror | `curl` of `https://ghcr.io/v2/channel-mirrors/conda-forge/noarch/tzdata/tags/list` with an anonymous pull token | `ghcr.io/channel-mirrors/conda-forge/<subdir>/<name>`, tags `<version>-<build>`, and `<subdir>/repodata.json:latest`. Package blobs are named by the sha256 in the lockfile. Blob downloads redirect (307) to `pkg-containers.githubusercontent.com`. pixi maps channel URLs to this layout. |
