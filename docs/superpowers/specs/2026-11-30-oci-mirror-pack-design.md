# oci-mirror-pack: a pull-through OCI mirror for conda-forge on Nebari

**Date:** 2026-11-30
**Owner:** Chuck McAndrew (dcmcand)
**Repo:** `nebari-dev/oci-mirror-pack` (to be created from `nebari-dev/software-pack-template`). This spec moves to `docs/superpowers/specs/` in that repo in the first slice.
**Source brief:** `~/devel/conda-mirror-pack-brief.md`. Agreed plan: https://github.com/nebari-dev/tapas/issues/25#issuecomment-7274560450
**Tracking:** org project "Intelligence Hub" (https://github.com/orgs/nebari-dev/projects/22)

## Intent

Tapas is moving per-person pixi environments from home directories to the pod's `/scratch` emptyDir (tapas#25, option B). Every restart, idle stop and reschedule then reinstalls the environment, including the full download from conda-forge. Nebi's server also runs `pixi add` / `pixi list` against conda-forge. We want those downloads to come from inside the cluster: fast, shared by every node, and surviving pod restarts.

The pack runs one CNCF Distribution registry (`registry:3`) in proxy mode in front of `ghcr.io`, storing what it fetches in S3. conda-forge publishes an OCI copy of its channel at `ghcr.io/channel-mirrors/conda-forge`, and pixi can use an OCI registry as a conda mirror (`oci://`). Clients list the mirror first and conda-forge second, so the mirror only ever makes installs faster, never makes them impossible.

The server side has nothing conda-specific in it: it is a pull-through cache of one upstream OCI registry. Hence the generic name. conda-forge through pixi is the first and documented use.

## Goals

- A Helm chart (`nebari-oci-mirror`) that runs a read-only, anonymous, in-cluster pull-through cache of one OCI registry (default `https://ghcr.io`), served over TLS on Service port 443.
- Storage in S3 or an S3-compatible store (AWS with IRSA or EKS Pod Identity, Hetzner Object Storage and similar with static keys), or a filesystem PVC for clusters without an object store.
- TLS from NIC's in-cluster CA, trusted by clients through NIC's trust bundle. No pack-owned CA.
- NetworkPolicy that admits only the namespaces (and optionally pods) listed in values, and limits egress.
- Restricted Pod Security.
- Docs a cluster admin can install from, and that tell client owners (Tapas, Nebi) exactly what to configure.
- CI: lint, helm-unittest, schema tests, pack-metadata check, and a kind integration test that runs `pixi install --frozen` through the mirror.

## Non-goals

- The Tapas chart change (tapas#25; Amit owns it) and Nebi's client config (an issue on nebari-dev/nebi once this pack exists).
- PyPI caching (registry:3 cannot proxy PyPI).
- Prewarming the cache from lockfiles.
- More than one replica per release (see Approaches).
- More than one upstream per release. A second upstream is a second release.
- Air-gapped clusters.

## Anti-goals (failure even if it "works")

- Anything that lets a client change what gets installed. The mirror may slow or break an install; it must never alter it. pixi checks the lockfile sha256 and the registry checks the blob digest; do not add anything (rewrites, alternative upstreams for the same path) that weakens that.
- Anything that accepts writes from clients: pushes, deletes, or credentials.
- Making clients depend on the mirror: the documented client config always lists conda-forge second.
- A pack-owned CA, or anything that asks clients to trust a new root.

## Constraints

- **pixi `oci://` mirrors always use HTTPS on port 443 and drop any port given** (brief, local test with pixi 0.83.0). So the Service port is 443.
- **pixi trusts only its built-in Mozilla roots** unless `tls-root-certs = "system"` or `SSL_CERT_FILE` / `SSL_CERT_DIR` is set (pixi v0.83.0 `docs/reference/pixi_configuration.md`, "tls-root-certs").
- **NIC provides the CA** on every `certificate.type`: ClusterIssuer `nebari-ca-issuer`, ConfigMap `nebari-trust-bundle` with key `ca-certificates.crt` in every namespace (NIC `docs/internal-certificates.md`, main at `8c7fe7b`). The root's name constraints permit only names under `svc` and `svc.cluster.local` (plus the domain on `selfsigned`) and no IP SANs, so clients must address the mirror as `<service>.<namespace>.svc`.
- **Restricted Pod Security** drops `NET_BIND_SERVICE`, so the container listens on 5000 and the Service maps 443 to it.
- **Distribution v3.1.2 facts** (source at tag `v3.1.2`, commit `3220848f15d9279c66a41aa0a257469e6aede1e9`):
  - The TLS certificate is loaded once at startup with `tls.LoadX509KeyPair` (`registry/registry.go:280`). No reload.
  - Tags are always resolved against the upstream first; the stored tag is used only when the upstream is unreachable (`registry/proxy/proxytagservice.go:20-41`). So `repodata.json:latest` is fresh whenever ghcr.io is up.
  - Proxy TTL defaults to 168h; `0` disables expiry (`registry/proxy/proxyregistry.go:26,48-58`; `docs/content/about/configuration.md:1288`). Expiry needs `storage.delete.enabled: true` (`docs/content/recipes/mirror.md:110-112`).
  - The TTL scheduler keeps one state file, `/scheduler-state.json`, in the storage driver and rewrites the whole file every 5 s (`registry/proxy/proxyregistry.go:67`, `registry/proxy/scheduler/scheduler.go:21,228-234`). Two instances sharing a storage location overwrite each other's schedule. The docs say only that instances over one backend each "maintain [their] own cache" (`docs/content/recipes/mirror.md:78-80`).
  - The S3 driver prefixes every path, including the state file, with `rootdirectory` (`registry/storage/driver/s3-aws/s3.go:1270-1271`), so separate prefixes in one bucket are separate storage locations.
  - Proxy mode refuses writes: blob upload `Create` (`registry/proxy/proxyblobstore.go:214-216`), manifest `Put` (`proxymanifeststore.go:94-97`), blob `Delete` (`proxyblobstore.go:230-232`), manifest `Delete` (`proxymanifeststore.go:99-101`, and `registry/handlers/manifests.go:440-443`). Even with `storage.delete.enabled`, the API cannot delete.
  - Proxy mode configures no HTTP secret (`registry/handlers/app.go:169-173`), so the chart needs no generated secret.
  - The S3 driver uses `aws-sdk-go v1.55.5` (`go.mod:12`), whose default chain supports IRSA (`AWS_WEB_IDENTITY_TOKEN_FILE`, vendored `aws/session/env_config.go:237`) and EKS Pod Identity (`AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`, vendored `aws/defaults/defaults.go:119`).
  - The image is Alpine with busybox, runs `registry serve /etc/distribution/config.yml`, has no `USER`, and declares `VOLUME /var/lib/registry` (`Dockerfile`, final stage).
- **ghcr.io blob downloads redirect** with a 307 to `https://pkg-containers.githubusercontent.com/ghcr1/blobs/sha256:...` (observed 2026-11-30 with `curl` against `channel-mirrors/conda-forge/noarch/tzdata`).
- **kind enforces NetworkPolicy** since v0.24.0 via kube-network-policies (kind v0.24.0 release notes). mem0-pack's CI uses kind v0.33.0.
- **EKS** enforces NetworkPolicy only with the VPC CNI network policy agent (NIC #675 / #801), and NetworkPolicy egress rules are by IP (`ipBlock`), never by hostname.
- Pinned versions: Nebari packs pin images by digest and check advisories; Tapas requires a version to be at least 14 days old before adoption. Distribution v3.1.2 was released 2026-09-24.
- Integration tests use `ghcr.io/prefix-dev/pixi:0.83.0-trixie-slim@sha256:e68dfe75f1cc276c65163a4bea38d964b5bf59fd7966bf9a433ee0498b095a95`.

## Approaches

Server software (decided in the brief, with tests): `registry:3` proxy over Harbor (answers 403 for content missing upstream, and pixi does not fall back on 403; nine containers; a privileged installer; about 4x slower cold) and Artifact Keeper (database, backend and UI for one job; needed lockfile features were unreleased). A shared node cache is ruled out (needs `hostPath`, forbidden by restricted PSS, and pixi hard-links cache files into envs).

Two choices were made in this design conversation:

**Replicas and expiry.** Considered:
- A. One replica, TTL on (168h). The setup upstream documents; storage bounded; a restart means about 15 s of fallback to conda-forge for clients.
- B. Several replicas, TTL off, an S3 lifecycle rule for growth. Survives a pod loss, but a lifecycle rule deletes blob data while the registry's link files remain, and it is untested whether the proxy then refetches or errors. Each new `repodata.json` is about 100 MB and would accumulate.
- C. Several replicas with TTL on. Rejected: they overwrite each other's `/scheduler-state.json`.

**Picked: A.** The Deployment has exactly one replica and strategy `Recreate`. Replicas are not a values option.

**Reversed 2026-11-30 (PR #6 docs check): back to the proxy TTL.** The amendment below rested on a wrong reading of the source: TTL expiry does free storage. After `blobs.Delete` the expiry callback calls `v.RemoveBlob` (`registry/proxy/proxyregistry.go:83-91`), which deletes the blob data (`registry/storage/vacuum.go:32-50`). Chuck chose to switch back to Approaches option A (one replica, TTL on): `proxy.ttl` from `cache.ttl` (default `"168h"`), `storage.delete.enabled: true`, no cleanup sidecar and no S3 lifecycle rule needed; still no blob-descriptor cache, so data lost or wiped by hand is re-fetched. A `ttl-expiry` e2e case proves expiry deletes the data on both backends. One replica stays mandatory (the scheduler state file). The amendment is kept below for the record; the findings about the startup dependency and the e2e changes in it still hold.

**Amended 2026-11-30 (PR #2 review), since reversed: storage is bounded by age, not by TTL.** In Distribution v3.1.2, TTL expiry deletes only the repository's link file (`registry/proxy/proxyregistry.go:68-83` -> `registry/storage/linkedblobstore.go:212-228,396-402`); the blob data stays until `registry garbage-collect` runs, which needs the registry stopped or read-only (`docs/content/about/garbage-collection.md:83`). So A's "storage bounded" did not hold. Distribution has no LRU or size cap for stored content (its only LRU is the in-memory descriptor cache), and S3 lifecycle rules expire by age, not last access. Considered: age-based cleanup; a periodic garbage-collect CronJob (downtime each run, RBAC to scale the Deployment, unclear what GC keeps of a cache pixi fills by digest); accepting growth with a documented manual wipe. Chuck picked plain age-based cleanup:
- `proxy.ttl` is fixed at `"0"`: no scheduler, no `/scheduler-state.json`.
- No `storage.cache` section: with no blob-descriptor cache every lookup reads storage (`registry/handlers/app.go:335-340`), and a missing data file is a miss that is re-fetched (`registry/proxy/proxyblobstore.go:71-77`).
- Filesystem: a `cleanup` sidecar in the registry pod deletes blob `data` files older than `cache.cleanup.maxAgeMinutes` (default 7 days) every `cache.cleanup.intervalMinutes`.
- S3: the admin sets a bucket lifecycle rule expiring objects under `<rootDirectory>/docker/registry/v2/blobs/` after the same age; the README says how.
- Cost: every package is re-fetched from upstream once per max age, even hot ones; empty link files remain (a few bytes each).
- Found in the same slice: the registry needs the upstream to start. At startup it GETs `<upstream>/v2/` to discover auth (`registry/proxy/proxyauth.go:49-79`) and panics if that fails (`registry/handlers/app.go:361-363`). A running pod keeps serving stored content when the upstream disappears, but a pod restarted during an upstream outage (or with egress blocked) crash-loops, and clients rely on their conda-forge fallback. Journey 2's proof was changed to match: restart first, then cut egress. This is a known gap for the README.
- Side effect: with no scheduler state file, several replicas sharing a bucket would no longer clobber each other. Replicas stay at one for now (the filesystem PVC is ReadWriteOnce, and nothing has tested more).

**Certificate reload.** Considered:
- A. A liveness probe that fails once the certificate on disk differs from the one the process loaded, so kubelet restarts the container.
- B. A CronJob that runs `kubectl rollout restart` on a schedule: an extra image, RBAC and moving part.
- (Reloader is not installed by NIC.)

**Picked: A.**

**Multiple releases per cluster** are supported (a second upstream, or separate caches). Rule: two releases must never share a storage location. The S3 `rootdirectory` defaults to `/<namespace>/<release>` so releases pointed at one bucket stay apart unless an admin overrides it.

## Decided design

1. **Chart** `nebari-oci-mirror` in `chart/`:
   - ConfigMap with the rendered Distribution config: `version: 0.1`, `log`, `http.addr: :5000`, `http.tls.certificate/key` from the mounted cert Secret, `proxy.remoteurl` from `upstream.url`, `proxy.ttl` from `cache.ttl` (default `"168h"`; see the reversal under Approaches), `storage.delete.enabled: true` (TTL expiry needs it; proxy mode still refuses API deletes), `storage.redirect.disable: true` (clients reach only the mirror; they cannot follow presigned S3 URLs through the NetworkPolicy and the brief's flow assumes the registry serves the bytes), no `storage.cache` section, and the storage driver section. Static S3 keys never go in the ConfigMap: they come from a Secret through `REGISTRY_STORAGE_S3_ACCESSKEY` / `REGISTRY_STORAGE_S3_SECRETKEY` env vars.
   - Deployment: 1 replica, `Recreate`, `registry:3.1.2` pinned by digest. Command `sh -c` wrapper that records `sha256sum` of `/etc/distribution/tls/tls.crt` to `/tmp/served-cert.sha256` and then `exec registry serve /etc/distribution/config.yml`. Liveness: exec `sha256sum -c -s /tmp/served-cert.sha256`. Readiness and startup: HTTPS GET `/v2/` on 5000. Volumes: config (ConfigMap), tls (Secret from the Certificate), `/tmp` emptyDir, and `/var/lib/registry` as an emptyDir (S3) or the PVC (filesystem).
   - Security context: `runAsNonRoot`, `runAsUser/Group 65532`, `fsGroup 65532` (for the PVC), `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`.
   - Service `<fullname>`, ClusterIP, port 443 named `https`, targetPort 5000.
   - cert-manager Certificate `<fullname>-tls` from ClusterIssuer `tls.issuer` (default `nebari-ca-issuer`), dnsNames `<fullname>.<ns>.svc` and `<fullname>.<ns>.svc.cluster.local`, Secret `<fullname>-tls`.
   - ServiceAccount `<fullname>` with `serviceAccount.annotations` (for IRSA's `eks.amazonaws.com/role-arn`). Pod Identity needs no annotation; it is an EKS association the admin creates for this ServiceAccount.
   - Optional PVC `<fullname>-data` when `storage.type: filesystem` and no `existingClaim`.
   - NetworkPolicy (below). No PodDisruptionBudget (a single replica with a PDB would block node drains).
2. **Storage values.** `storage.type: s3 | filesystem`. S3: `bucket`, `region`, `regionEndpoint` (S3-compatible), `forcePathStyle`, `rootDirectory` (default `/<namespace>/<release>`), `auth: irsa | podIdentity | staticKeys`, `existingSecret` with keys `access-key` / `secret-key` for `staticKeys`. Filesystem: `size`, `storageClassName`, `existingClaim`.
3. **TLS contract.** Clients reach `https://<fullname>.<namespace>.svc` (port 443 implied) and trust it by mounting `nebari-trust-bundle` and setting `SSL_CERT_FILE=/<mount>/ca-certificates.crt` (or `tls-root-certs = "system"` with the bundle installed into the system store). Documented in `docs/architecture/contracts.md`.
4. **Client config** (documented, owned by consumers):
   ```toml
   [mirrors]
   "https://conda.anaconda.org/conda-forge" = ["oci://<fullname>.<namespace>.svc/channel-mirrors/conda-forge", "https://conda.anaconda.org/conda-forge"]
   ```
5. **NetworkPolicy** (`networkPolicy.enabled`, default true):
   - Ingress: TCP 5000 (the pod port the Service targets) from each `callers[]` entry: `namespace` required, `podSelector` optional (absent means every pod in that namespace). At least one caller is required when the policy is enabled (checked in templates, as mem0-pack does).
   - Egress (`networkPolicy.egress.enabled`, default true): DNS to kube-dns; TCP 443 to `networkPolicy.egress.upstreamCIDRs` (default `0.0.0.0/0` except `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`), which covers ghcr.io, `pkg-containers.githubusercontent.com` and public S3 endpoints; when `storage.s3.auth: podIdentity`, TCP 80 to `169.254.170.23/32` (EKS Pod Identity agent); `networkPolicy.egress.extra` for anything else (an in-cluster or private S3 endpoint). Admin docs state that standard NetworkPolicy cannot name hosts, how to narrow the CIDRs (the upstream, its blob redirect host `pkg-containers.githubusercontent.com`, which is in GitHub's `web` meta ranges rather than `packages`, and S3; corrected in PR #4 review), which private endpoints need `extra` (STS or S3 interface endpoints, private S3-compatible stores, an HTTPS proxy), and that on EKS nothing is enforced without the VPC CNI policy agent.
6. **Docs:** `README.md` as the install guide (as mem0-pack does): prerequisites (NIC cert-manager and trust-manager, an S3 bucket or a StorageClass), install, values table, the client config for pixi, TLS/trust, S3 options including IRSA and Pod Identity, what happens when the mirror is down (clients fall back if conda-forge is listed second), one release per storage location, the single-replica restart behavior, the open-proxy note (any client the NetworkPolicy admits can pull any public image from the upstream into the bucket), and the known gap (a package missing or late on `ghcr.io/channel-mirrors/conda-forge` gets a 500 and clients fall back only if conda-forge is listed second; air-gapped clusters need a different design). `examples/nebari-values.yaml` and `examples/argocd-app.yaml`.
7. **Repo hygiene** as mem0-pack: `pack-metadata.yaml` (`level: experimental`, `nebariapp_integration: none`, `docs_site: false`), CODEOWNERS, AGENTS.md (with the contracts pointer), CLAUDE.md gitignored, workflows `lint.yaml`, `test.yaml`, `e2e.yaml`, `release.yaml` (calls `nebari-dev/.github` `pack-release.yaml@v1` with `chart-path: chart`, `chart-name: nebari-oci-mirror`, no `tag-paths` since the pack ships no image), `add-to-project.yaml`. Third-party actions pinned by commit SHA. A row in `nebari-dev/software-pack-dashboard`.
8. **Follow-up outside this repo:** open an issue on nebari-dev/nebi for its client config, add it to project 22.

## Left to the builder

- The `registry:3.1.2` multi-arch index digest, and an advisory check recorded in the repo's dependency notes.
- The S3-compatible server for the kind test, pinned by digest. MinIO's community images may no longer be published (unverified; check before choosing); Garage or SeaweedFS are alternatives.
- How the cert-renewal test forces a renewal (`cmctl renew` or deleting the Secret).
- How the push test talks to the registry (a pinned `curl` image is enough: `POST /v2/<repo>/blobs/uploads/` and `DELETE` of a manifest must both fail).
- Resource requests and limits defaults.

## Resolved at review

- **Missing-upstream test case (journey 4).** The earlier local test (tapas session `fa215e62`, case T3) pointed the client's mirror at a repository path that does not exist on ghcr.io, `oci://<mirror>/channel-mirrors/no-such-channel`, with conda-forge second. The real registry, proxying the real ghcr.io, answered 500 and pixi fell back per file; the same mirror alone failed (control T3b). CI reproduces exactly this: same chart, same upstream, a client mirror path under `channel-mirrors/` that ghcr.io lacks. It exercises ghcr.io's real answer for missing content, so no second upstream is needed. A control run with the broken mirror alone must fail, proving the packages came from conda-forge.
- **int-hub-test (journey 7).** NetworkPolicy enforcement on EKS lands with NIC #801 (open, expected to merge soon); journey 5 on int-hub-test waits for it to be deployed there. The S3 bucket, IAM role and Pod Identity association are created with the OpenTofu in `deploy/aws/` (added after Slice 7 at Chuck's request; see Deviations) before journey 8; the README lists exactly what they must grant. Journey 7 tests `auth: podIdentity`, so the Pod Identity egress rule is checked on a real cluster.
- **Repo.** Created from `nebari-dev/software-pack-template`, then aligned with mem0-pack where they differ. Creating it waits for Chuck's go-ahead.
- **Promotion.** All inferred patterns and contracts are promoted (Chuck, 2026-11-30).

## Program Design
**Scale:** full

Grounding: this is a new repo, so grounding is against the repo it is modeled on (`nebari-dev/mem0-pack`, `origin/main` at `ce6c18f`, read: `AGENTS.md`, `docs/architecture/contracts.md`, `docs/architecture/patterns.md`, `chart/templates/networkpolicy.yaml`, `chart/templates/deployment.yaml`, `pack-metadata.yaml`, `.github/workflows/e2e.yaml`, `tests/e2e/kind-e2e.sh`), NIC (`docs/internal-certificates.md`, `pkg/argocd/templates/apps/`), and Distribution v3.1.2 source.

### Existing patterns
| Pattern | Tag | Source | Promote? |
|---|---|---|---|
| Deterministic renders: no `lookup` or random functions in templates | [documented: mem0-pack docs/architecture/patterns.md] | mem0-pack `chart/tests/deterministic.sh` | n/a |
| Pack layout: `chart/` with helm-unittest suites and wiring scripts, `examples/` with deploy values and an ArgoCD Application | [documented: mem0-pack docs/architecture/patterns.md] | mem0-pack `chart/`, `examples/` | n/a |
| Commands in AGENTS.md mirror CI; new chart checks go in `lint.yaml` (static) or `test.yaml` (unit) | [documented: mem0-pack AGENTS.md] | mem0-pack `.github/workflows/` | n/a |
| Releases through `nebari-dev/.github` `pack-release.yaml@v1`, triggered by a `Chart.yaml` version bump | [documented: mem0-pack AGENTS.md] | mem0-pack `.github/workflows/release.yaml` | n/a |
| Third-party actions pinned to a full commit SHA with a version comment; downloaded tools checked by sha256 | [documented: mem0-pack AGENTS.md] | mem0-pack `.github/workflows/e2e.yaml` | n/a |
| `pack-metadata.yaml` validated against the dashboard schema | [documented: mem0-pack AGENTS.md] | mem0-pack `chart/tests/check-pack-metadata.sh` | n/a |
| Contracts in `docs/architecture/contracts.md`, updated in the same PR | [documented: mem0-pack AGENTS.md] | mem0-pack `docs/architecture/contracts.md` | n/a |
| In-cluster TLS from `nebari-ca-issuer`, trust through `nebari-trust-bundle` | [documented: NIC docs/internal-certificates.md] | NIC `pkg/argocd/templates/manifests/security/` | n/a |
| One `callers[]` list drives the server's NetworkPolicy ingress, each entry `namespace` + `podSelector`; at least one required, checked in templates not the schema | [inferred] | mem0-pack `chart/templates/networkpolicy.yaml`, contracts row "Chart values callers list" | yes |
| NetworkPolicy egress behind `networkPolicy.egress.enabled`: kube-dns rule, pack-specific rules, then `networkPolicy.egress.extra` | [inferred] | mem0-pack `chart/templates/networkpolicy.yaml:31-58` | yes |
| Restricted container security context from one helper, applied to every container | [inferred] | mem0-pack `chart/templates/deployment.yaml:36-37,74-75,106-107` | yes |
| kind e2e driver `tests/e2e/kind-e2e.sh up|test|down`, pinned node image by digest, failure dump of pods, events and logs | [inferred] | mem0-pack `tests/e2e/kind-e2e.sh`, `.github/workflows/e2e.yaml` | yes |

### Component contracts
| Contract | Status | Owner | Consumers | Verified by | Promote? | Notes |
|---|---|---|---|---|---|---|
| Mirror endpoint | new | oci-mirror-pack | Tapas pods (planned, tapas#25), Nebi server (planned) | n/a (new) | n/a | `https://<fullname>.<namespace>.svc:443`, OCI Distribution read API. Read-only, anonymous. |
| Mirror trust | new | oci-mirror-pack | Tapas pods, Nebi server | n/a (new) | n/a | Certificate from `nebari-ca-issuer`, trusted via `nebari-trust-bundle` key `ca-certificates.crt`. Clients must use the `.svc` name, not an IP or a short name. |
| NIC in-cluster CA | unchanged | nebari-infrastructure-core | oci-mirror-pack (new consumer), Keycloak, other packs | `git -C ~/devel/nebari-infrastructure-core grep -n "nebari-ca-issuer\|nebari-trust-bundle" origin/main -- docs/internal-certificates.md pkg/argocd/templates/manifests/security` | n/a | ClusterIssuer `nebari-ca-issuer`, ConfigMap `nebari-trust-bundle` (`ca-certificates.crt`) in every namespace. Documented in NIC. |
| Chart values | new | oci-mirror-pack | cluster admins, `examples/nebari-values.yaml` | n/a (new) | n/a | `upstream.url`, `cache.ttl`, `storage.*`, `tls.issuer`, `callers[]`, `networkPolicy.*`, `serviceAccount.annotations`. Schema in `values.schema.json`. |
| pixi mirrors entry | new | oci-mirror-pack (documents it) | Tapas chart (planned), Nebi (planned) | n/a (new) | n/a | pixi `[mirrors]` entry with the `oci://` mirror first and the channel second. The fallback depends on the second entry. |
| Distribution 5xx fallback | unchanged (implicit) | distribution/distribution, prefix-dev/pixi | oci-mirror-pack's fallback promise | integration test `missing-upstream` case | yes | Distribution proxy answers 5xx (observed 500) for content missing upstream, and pixi falls back on it. Harbor's 403 broke this. A Distribution or pixi upgrade can change it silently, so the e2e case pins it. |
| Upstream layout | unchanged (implicit) | conda-forge infra | pixi clients through the mirror | `curl` against `ghcr.io/v2/channel-mirrors/conda-forge/noarch/tzdata/tags/list` (run 2026-11-30) | yes | `ghcr.io/channel-mirrors/conda-forge/<subdir>/<name>`, tags `<version>-<build>` and `repodata.json:latest`. Not ours; pixi maps channel URLs to it. |
| Storage layout | new | oci-mirror-pack | cluster admins running several releases | n/a (new) | n/a | One release per storage location (`rootdirectory` or PVC). Sharing one would mix caches and let two TTL schedulers overwrite each other's `scheduler-state.json`. |

**Mirror endpoint.** Promises: TLS on 443 at `<fullname>.<namespace>.svc` and `.svc.cluster.local`; `GET`/`HEAD` of `/v2/`, manifests and blobs for any repository under the upstream; tags resolved against the upstream on every request while it is reachable, from storage otherwise; blobs served from storage once fetched, until `cache.ttl` after they were fetched from upstream, when Distribution deletes their data; then re-fetched on the next request. Requires: the caller is in a namespace (and matches the pod selector) listed in `callers`. Errors: 500 when the upstream lacks the content or is unreachable and storage has no copy; `UNSUPPORTED` for any upload, mount or delete; connection timeout for callers the NetworkPolicy does not admit (where NetworkPolicy is enforced). Downtime: during a restart (upgrade, cert renewal, node drain) the Service has no endpoint for roughly the startup time; clients that list the channel second fall back.

**Mirror trust.** Promises: the serving certificate chains to the NIC root in `nebari-trust-bundle`, is renewed by cert-manager, and the pod restarts onto the renewed certificate within about the kubelet sync period plus three liveness failures. Requires: clients mount the bundle and point `SSL_CERT_FILE` at it (or install it into the system store and set `tls-root-certs = "system"`).

**Chart values.** Promises: the schema rejects unknown keys and wrong types; templates fail the render when `networkPolicy.enabled` and `callers` is empty, when `storage.type: s3` lacks `bucket`, when it lacks `region` (always required: Distribution's driver checks it without an endpoint, and aws-sdk-go v1 signs with it with one), and when `auth: staticKeys` lacks `existingSecret`.

**Storage layout.** Promises: by default each release writes under `/<namespace>/<release>` in the bucket. Requires: admins who override `rootDirectory` or share a PVC keep releases apart.

### Deviations
| Pattern | Deviation | Reason |
|---|---|---|
| `callers[]` entries carry `namespace`, `serviceAccount`, `podSelector` (mem0-pack) | Entries carry `namespace` and an optional `podSelector`, which is a full LabelSelector (mem0-pack's is a bare label map); no `serviceAccount` | There is no Secret to grant, the main consumer is a whole app namespace (Tapas), and a LabelSelector allows `matchExpressions`. The schema rejects the bare-map shape. |
| Pack ships first-party images built by `pack-build-image.yaml` (mem0-pack) | No image build; the chart uses upstream `registry:3` by digest | Nothing to add to the upstream image; the cert-check wrapper is a shell one-liner. |
| NIC keeps per-app cloud prerequisites in its EKS module (`nebari-dev/eks-cluster`, e.g. `modules/longhorn-backup`) | The pack ships its own OpenTofu root module, `deploy/aws/`, for its bucket, IAM role and Pod Identity association | Chuck asked for it in the pack: usable without a NIC release, and on clusters NIC did not build. Same module and version NIC uses (eks-pod-identity 2.7.0). |

### Data models and types

`values.yaml` (defaults shown; the schema sets `additionalProperties: false` at every level):

```yaml
image:
  repository: docker.io/library/registry
  tag: "3.1.2"
  digest: "sha256:<pinned>"
  pullPolicy: IfNotPresent
upstream:
  url: https://ghcr.io          # one upstream per release
cache:
  ttl: "168h"                   # Go duration; "0" never expires; expiry deletes the blob data
storage:
  type: s3                      # s3 | filesystem
  s3:
    bucket: ""
    region: ""
    regionEndpoint: ""          # S3-compatible stores
    forcePathStyle: false
    rootDirectory: ""           # empty: /<namespace>/<release>
    auth: irsa                  # irsa | podIdentity | staticKeys
    existingSecret: ""          # staticKeys: keys access-key, secret-key
  filesystem:
    size: 50Gi
    storageClassName: ""
    existingClaim: ""
tls:
  issuer:
    name: nebari-ca-issuer
    kind: ClusterIssuer
callers: []                     # - namespace: javo-apps
                                #   podSelector: {}   # optional
networkPolicy:
  enabled: true
  egress:
    enabled: true
    upstreamCIDRs:
      - cidr: 0.0.0.0/0
        except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16]
    extra: []
serviceAccount:
  annotations: {}
resources: {}
nodeSelector: {}
tolerations: []
affinity: {}
```

Rendered Distribution config (ConfigMap `<fullname>-config`, key `config.yml`), S3 case:

```yaml
version: 0.1
log: {level: info, formatter: json}
http:
  addr: :5000
  tls: {certificate: /etc/distribution/tls/tls.crt, key: /etc/distribution/tls/tls.key}
  headers: {X-Content-Type-Options: [nosniff]}
proxy:
  remoteurl: https://ghcr.io
  ttl: "0"
storage:
  delete: {enabled: true}
  redirect: {disable: true}
  s3: {bucket: ..., region: ..., regionendpoint: ..., forcepathstyle: ..., rootdirectory: /<ns>/<release>}
```

### Method signatures

Chart named templates (`chart/templates/_helpers.tpl`), each taking the root context unless noted:

- `nebari-oci-mirror.fullname`, `.name`, `.labels`, `.selectorLabels`, `.serviceAccountName` (template-standard)
- `nebari-oci-mirror.image`: `<repository>:<tag>@<digest>`
- `nebari-oci-mirror.rootDirectory`: `storage.s3.rootDirectory` or `/<Release.Namespace>/<Release.Name>`
- `nebari-oci-mirror.serviceHost`: `<fullname>.<Release.Namespace>.svc`
- `nebari-oci-mirror.config`: the Distribution config as YAML
- `nebari-oci-mirror.containerSecurityContext`: restricted context (argument: UID)
- `nebari-oci-mirror.validate`: fails the render on the rules in "Chart values" above

Test scripts:

- `tests/e2e/kind-e2e.sh [up|test|down]`
- `tests/e2e/run.sh [case...]`, cases `cold warm expired ttl-expiry mirror-down missing-upstream push-refused netpol cert-renewal`; `STORAGE=filesystem|s3` picks the backend

### Program layout
```text
+ AGENTS.md                         (mem0-pack AGENTS.md shape)
+ CODEOWNERS
+ README.md                         (install guide, mem0-pack README shape)
+ pack-metadata.yaml
+ .gitignore                        (includes CLAUDE.md)
+ chart/Chart.yaml                  (name nebari-oci-mirror)
+ chart/values.yaml
+ chart/values.schema.json
+ chart/templates/_helpers.tpl
+ chart/templates/configmap.yaml
+ chart/templates/deployment.yaml
+ chart/templates/service.yaml
+ chart/templates/certificate.yaml
+ chart/templates/serviceaccount.yaml
+ chart/templates/pvc.yaml
+ chart/templates/networkpolicy.yaml (mem0-pack networkpolicy.yaml shape)
+ chart/templates/NOTES.txt         (prints the client [mirrors] entry)
+ chart/tests/*_test.yaml           (one suite per template, plus schema_test.yaml)
+ chart/tests/check-pack-metadata.sh, deterministic.sh, values-wiring.sh (from mem0-pack)
+ docs/architecture/contracts.md
+ docs/architecture/patterns.md     (only rows promoted at spec review)
+ docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md (this file)
+ examples/nebari-values.yaml, examples/argocd-app.yaml
+ tests/e2e/kind-e2e.sh, tests/e2e/run.sh, tests/e2e/kind-config.yaml (1 control plane, 2 workers)
+ deploy/aws/                       (OpenTofu: bucket, Pod Identity role, association; added after Slice 7)
+ tests/e2e/fixtures/env/{pixi.toml,pixi.lock}
+ .github/workflows/{lint,test,e2e,release,add-to-project}.yaml
+ .github/scripts/check-template-leftovers.sh
```

### Call stacks
```text
Production (package fetch, cold):
  pixi install --frozen (client pod, mirror first)
    → GET https://<fullname>.<ns>.svc/v2/channel-mirrors/conda-forge/<subdir>/<name>/blobs/sha256:<d>
      → NetworkPolicy ingress (callers) → Service :443 → pod :5000 (TLS, cert from <fullname>-tls)
        → handlers blobHandler.GetBlob
          → proxyBlobStore.ServeBlob (proxyblobstore.go:83)
            → serveLocal (proxyblobstore.go:71): S3 Stat miss
            → remote GET ghcr.io → 307 → pkg-containers.githubusercontent.com
            → copyContent (proxyblobstore.go:45): stream to client and write to S3 under rootdirectory
    → pixi verifies sha256 against pixi.lock

Production (package fetch, warm): as above, serveLocal hits; no upstream call.

Production (repodata):
  pixi → GET .../repodata.json/manifests/latest
    → proxyManifestStore.Get (proxymanifeststore.go:41)
      → proxyTagService.Get (proxytagservice.go:23): remote tag first, stored tag if remote fails
    → GET blob by the manifest's layer digest (as package fetch)

Production (certificate renewal):
  cert-manager renews Certificate <fullname>-tls → Secret updated
    → kubelet refreshes the mounted Secret
      → liveness exec `sha256sum -c -s /tmp/served-cert.sha256` fails (failureThreshold 3)
        → kubelet restarts container → wrapper records new hash → registry loads new cert (registry.go:280)

Production (TTL expiry):
  proxyBlobStore (fetch committed) → scheduler.AddBlob(ttl) (proxyblobstore.go:159-163) → scheduler-state.json within 5 s
  ttl later: OnBlobExpire → blobs.Delete (link) → Vacuum.RemoveBlob (data) (proxyregistry.go:66-91, vacuum.go:32-50)
  next request for that digest → serveLocal Stat fails (no descriptor cache) → re-fetch from upstream

Test (kind):
  kind-e2e.sh up → kind cluster (3 nodes) → cert-manager + trust-manager (pinned)
    → test CA ClusterIssuer named nebari-ca-issuer + Bundle nebari-trust-bundle
    → S3-compatible server + bucket → helm install chart -f tests/e2e/ci-values.yaml
  run.sh <case> → kubectl run pixi pod (pinned image) in a caller namespace, nodeName pinned per case
```

### Component trees and DI
```text
Release <release> in <ns>
  ServiceAccount <fullname>           ← serviceAccount.annotations (IRSA role)
  Certificate <fullname>-tls          ← tls.issuer → Secret <fullname>-tls
  ConfigMap <fullname>-config         ← nebari-oci-mirror.config(upstream, cache, storage)
  [PVC <fullname>-data]               ← storage.type=filesystem, no existingClaim
  Deployment <fullname> (1, Recreate)
    containers: registry only
    mounts: config ← ConfigMap; tls ← Secret <fullname>-tls; /tmp, /var/lib/registry ← emptyDir or PVC
    env:    REGISTRY_STORAGE_S3_ACCESSKEY/SECRETKEY ← storage.s3.existingSecret (staticKeys only)
  Service <fullname> :443 → :5000
  NetworkPolicy <fullname>            ← callers[], networkPolicy.egress.*
External, injected by the platform: ClusterIssuer nebari-ca-issuer, ConfigMap nebari-trust-bundle (clients)
```

### Test approach and seams
| Boundary | Seam | Real/fake | Level | Proves |
|---|---|---|---|---|
| Templates ← values | helm-unittest per template | fake (render only) | unit | every value is wired, defaults, `rootDirectory` default, validation failures, restricted security context, digest-pinned image |
| Values schema | `schema_test.yaml` | fake | unit | unknown keys and bad types rejected |
| Render determinism | `deterministic.sh` | fake | unit | two renders identical |
| Values ↔ README / examples | `values-wiring.sh` | fake | unit | documented values exist |
| pack-metadata | `check-pack-metadata.sh` | real schema | unit | dashboard schema passes |
| Registry ↔ upstream | `upstream.url`, egress | real ghcr.io (cold); restart, then the chart policy's `upstreamCIDRs` emptied with `helm upgrade` (warm) | integration | pull-through and serving from storage |
| Registry ↔ expiry | `cache.ttl`; deleted blob data | real TTL scheduler with a 1-minute ttl (ttl-expiry); data deleted out of band (expired) | integration | expiry deletes the data on both backends; missing data is re-fetched |
| Registry ↔ S3 | `storage.s3` | real S3-compatible server in kind; real S3 with IRSA/Pod Identity on int-hub-test | integration | S3 driver, rootdirectory, auth chain |
| Registry ↔ filesystem | `storage.type: filesystem` | real PVC in kind | integration | the filesystem option works cold and warm |
| Client ↔ TLS | `tls.issuer` | test CA issuer named `nebari-ca-issuer` in kind; real NIC on int-hub-test | integration | pixi trusts the cert through the bundle |
| Client ↔ NetworkPolicy | `callers` | kind kube-network-policies; EKS VPC CNI on int-hub-test | integration | admitted vs refused namespaces |
| Cert reload | liveness exec | real cert-manager renewal | integration | restart onto the new cert |

## Journeys

| # | Item | Proof | Check method | Evidence |
|---|------|-------|--------------|----------|
| 1 | A Tapas-style pod installs an env through the mirror with an empty cache | Storage is emptied and checked empty; a pixi pod in a caller namespace mounts `nebari-trust-bundle`, sets `SSL_CERT_FILE`, lists only the mirror, and runs `pixi install --frozen` on the fixture lockfile: exits 0, and each package's blob is then stored under the release's root directory (bucket or PVC), so the bytes came through the mirror and were kept | automated: `tests/e2e/run.sh cold` | |
| 2 | A second pod on another node is served from storage, not ghcr.io | The registry pod is restarted (nothing in memory), then its internet egress is cut by a NetworkPolicy (ghcr.io checked unreachable from the pod); a pixi pod with an empty cache, pinned to the other worker node, installs the same lockfile through the mirror alone and exits 0 | automated: `tests/e2e/run.sh warm` (2-worker kind) | |
| 3 | The mirror being down does not stop installs | Deployment scaled to 0; install with mirror first and conda-forge second exits 0 | automated: `tests/e2e/run.sh mirror-down` | |
| 4 | A package missing upstream does not stop installs | Client mirror `oci://<mirror>/channel-mirrors/no-such-channel` first, conda-forge second: the registry answers 500 for every package (ghcr.io lacks the repo) and the install exits 0; the control with that mirror alone fails | automated: `tests/e2e/run.sh missing-upstream` | |
| 5 | Pushes and deletes are refused | `POST /v2/<repo>/blobs/uploads/` and `DELETE /v2/<repo>/manifests/<digest>` both fail with `UNSUPPORTED`; the bucket object count under `rootdirectory` is unchanged | automated: `tests/e2e/run.sh push-refused` | |
| 6 | A client outside the allowed namespaces is refused | A TCP connect to the Service on 443 from a namespace not in `callers` times out; the same from a caller namespace succeeds | automated: `tests/e2e/run.sh netpol` | |
| 7 | A renewed certificate is picked up with no manual step | After a forced renewal, the container restarts, the served certificate's serial equals the new Secret's, and a following install exits 0 | automated: `tests/e2e/run.sh cert-renewal` | |
| 8 | It works on the NIC dev cluster int-hub-test | On int-hub-test (EKS, 2 nodes, `nebari-ca-issuer`, S3 through Pod Identity): journeys 1, 2 (across both nodes), 3, 4, 5 and 6 by hand; 6 after NIC #801 is deployed there | narrated: kubectl and pixi transcripts, bucket listing | |
