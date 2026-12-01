# oci-mirror-pack Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Nebari pack (`nebari-dev/oci-mirror-pack`, chart `nebari-oci-mirror`) that runs a read-only, in-cluster, S3-backed pull-through cache of ghcr.io that pixi uses as a conda-forge mirror.

**Architecture:** One `registry:3.1.2` Deployment (1 replica, `Recreate`) in proxy mode, config rendered into a ConfigMap, TLS from NIC's `nebari-ca-issuer` on Service port 443, S3 or filesystem storage, NetworkPolicy from a `callers[]` list. A shell wrapper records the served certificate's hash, and a liveness probe restarts the container after renewal. CI: helm-unittest, schema and render checks, and a kind e2e that runs pinned pixi through the mirror.

**Tech Stack:** Helm 4 (v4.3.2), helm-unittest v1.2.1, Distribution `registry:3.1.2`, cert-manager v1.17.2 and trust-manager v0.22.1 (NIC's pins), kind v0.33.0, pixi 0.83.0, bash.

**Spec:** `docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md` (until the repo exists: `~/devel/oci-mirror-pack-design/2026-11-30-oci-mirror-pack-design.md`)

## Journeys

| # | Item | Proof | Check method | Evidence |
|---|------|-------|--------------|----------|
| 1 | A Tapas-style pod installs an env through the mirror with an empty cache | Storage is emptied and checked empty; a pixi pod in a caller namespace mounts `nebari-trust-bundle`, sets `SSL_CERT_FILE`, lists only the mirror, and runs `pixi install --frozen` on the fixture lockfile: exits 0, and each package's blob is then stored under the release's root directory (bucket or PVC), so the bytes came through the mirror and were kept | automated: `tests/e2e/run.sh cold` || PASS `cold`, filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). Also journey 8 on int-hub-test. |
| 2 | A second pod on another node is served from storage, not ghcr.io | The registry pod is restarted (nothing in memory), then its internet egress is cut by a NetworkPolicy (ghcr.io checked unreachable from the pod); a pixi pod with an empty cache, pinned to the other worker node, installs the same lockfile through the mirror alone and exits 0 | automated: `tests/e2e/run.sh warm` (2-worker kind) || PASS `warm`, filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). Also journey 8 (cross-node on EKS). |
| 3 | The mirror being down does not stop installs | Deployment scaled to 0; install with mirror first and conda-forge second exits 0 | automated: `tests/e2e/run.sh mirror-down` || PASS `mirror-down`, filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). |
| 4 | A package missing upstream does not stop installs | Client mirror `oci://<mirror>/channel-mirrors/no-such-channel` first, conda-forge second: the registry answers 500 for every package (ghcr.io lacks the repo) and the install exits 0; the control with that mirror alone fails | automated: `tests/e2e/run.sh missing-upstream` || PASS `missing-upstream`, filesystem and s3 (registry log: blob 500 for no-such-channel; control fails): [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). |
| 5 | Pushes and deletes are refused | `POST /v2/<repo>/blobs/uploads/` and `DELETE /v2/<repo>/manifests/<digest>` both fail with `UNSUPPORTED`; the bucket object count under `rootdirectory` is unchanged | automated: `tests/e2e/run.sh push-refused` || PASS `push-refused` (upload, manifest, tag and blob deletes all 405 UNSUPPORTED; stored count unchanged), filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). |
| 6 | A client outside the allowed namespaces is refused | A TCP connect to the Service on 443 from a namespace not in `callers` times out; the same from a caller namespace succeeds | automated: `tests/e2e/run.sh netpol` || PASS `netpol` (caller curl rc 0, non-caller rc 28), filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). |
| 7 | A renewed certificate is picked up with no manual step | After a forced renewal, the container restarts, the served certificate's serial equals the new Secret's, and a following install exits 0 | automated: `tests/e2e/run.sh cert-renewal` || PASS `cert-renewal` (0 restarts before, exactly 1 after, Unhealthy event from the certificate probe, new serial served), filesystem and s3: [E2E run 46532842385](https://github.com/nebari-dev/oci-mirror-pack/actions/runs/46532842385) (head 2ac7b8f, both backends). |
| 8 | It works on the NIC dev cluster int-hub-test | On int-hub-test (EKS, 2 nodes, `nebari-ca-issuer`, S3 through Pod Identity): journeys 1, 2 (across both nodes), 3, 4, 5 and 6 by hand; 6 after NIC #801 is deployed there | narrated: kubectl and pixi transcripts, bucket listing || PASS on int-hub-test, 2026-12-01 (chart 0.1.0-alpha.1 via Argo CD, nic-test ef3d531; S3 + Pod Identity from deploy/aws). 1 cold: mirror-only install on node ...132-144, both blobs stored in S3, no AccessDenied. 2 warm: registry restarted, mirror-only install on node ...155-198 served from storage (no upstream fetch logged). 3 unreachable (non-caller, conda-forge second): installed via fallback in 85 s; mirror-only control failed with a TCP connect timeout. 4 missing upstream: 2 blob 500s, fallback install OK; control failed with 500. 5 upload/manifest/tag/blob delete all 405 UNSUPPORTED, S3 object count 16 -> 16. 6 caller 200, non-caller curl rc 28 (EKS VPC CNI enableNetworkPolicy=true). Live checks: cache misses work (no 403 on missing keys), writes succeed on the bucket-owner-enforced bucket. |

## Global Constraints

- Image `docker.io/library/registry:3.1.2` pinned by multi-arch index digest; advisory check recorded in `docs/dependencies.md`. Distribution v3.1.2 released 2026-09-24 (meets the 14-day rule).
- pixi image in tests: `ghcr.io/prefix-dev/pixi:0.83.0-trixie-slim@sha256:e68dfe75f1cc276c65163a4bea38d964b5bf59fd7966bf9a433ee0498b095a95`.
- Every image in charts and tests pinned by digest; every third-party action pinned by full commit SHA with a version comment; downloaded binaries checked by sha256.
- Chart name `nebari-oci-mirror`; fullname `<release>-nebari-oci-mirror`, or the release name when it contains `nebari-oci-mirror`, truncated to 63 chars.
- Service port 443 named `https`, targetPort 5000. Client host is `<fullname>.<namespace>.svc`. Never an IP SAN.
- Deployment: exactly 1 replica, strategy `Recreate`. No `replicas` value. No PodDisruptionBudget.
- Restricted Pod Security on every container: `runAsNonRoot: true`, `runAsUser: 65532`, `runAsGroup: 65532`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile.type: RuntimeDefault`; pod `fsGroup: 65532`.
- Templates never call `lookup` or random functions; `chart/tests/deterministic.sh` must pass.
- Contracts change `docs/architecture/contracts.md` in the same PR.
- No em dashes in any file. No AI attribution in commits or PRs. `CLAUDE.md` is gitignored.
- Implementers never commit, push or open PRs; the controller does at each slice Checkpoint after asking Chuck.

## Review Focus

1. **Config change without a pod restart.** `helm upgrade` that changes `upstream.url` or `cache.ttl` must roll the pod; a reasonable admin expects the new setting live. Pinned by a `checksum/config` pod annotation test in Task 3.
2. **Long release or namespace names.** The Service name, the Certificate's dnsNames and the NOTES client host must all use the same truncated fullname, or TLS fails with a name mismatch. Pinned in Task 3.
3. **`cache.ttl` written as a bare number** (`ttl: 0` in YAML is an int). Distribution reads an int as nanoseconds. The schema must require a string matching a Go duration. Pinned in Task 2.
4. **`rootDirectory` spelling and the lifecycle prefix.** The S3 driver trims slashes (`s3.go:1270-1272`), so `foo`, `/foo` and `/foo/` are the same prefix `foo/`; the schema still normalizes to `^/` with no trailing `/`, and the default helper produces `/<ns>/<release>`. (After the Slice 6 reversal no lifecycle rule is needed; an admin who adds one anyway must use the key prefix without the leading slash.) Pinned in Task 6 (schema) and the README (Task 14). (Corrected in PR #3 review.)
5. **A caller entry with no `podSelector`** must admit the whole namespace, and `podSelector: {}` must mean the same. Pinned in Task 9.

---

## Slice Map
| # | Slice | Repos | PRs | Depends on | Journeys |
|---|---|---|---|---|---|
| 1 | Bootstrap the repo, registries and CI | oci-mirror-pack | oci-mirror-pack#1 | - | none (rationale: scaffolding, docs registries and CI with no runnable chart yet) |
| 2 | A working mirror on filesystem storage with TLS | oci-mirror-pack | oci-mirror-pack#2 | Slice 1 | 1, 3, 4, 5 |
| 3 | S3 storage | oci-mirror-pack | oci-mirror-pack#3 | Slice 2 | 1, 2, 5 |
| 4 | NetworkPolicy | oci-mirror-pack | oci-mirror-pack#4 | Slice 2 | 6 |
| 5 | Certificate renewal restart | oci-mirror-pack | oci-mirror-pack#5 | Slice 2 | 7 |
| 6 | Bound storage with the proxy TTL | oci-mirror-pack | oci-mirror-pack#7 | Slice 5 | none (rationale: replaces the storage-bounding mechanism; no journey's capability changes, the expiry e2e case proves the new mechanism) |
| 7 | Install docs, examples, first release and dashboard row | oci-mirror-pack, software-pack-dashboard | oci-mirror-pack#6, software-pack-dashboard#30 | Slice 6 | none (rationale: docs and release packaging; journeys are proven by slices 2-6 and 8) |
| 8 | Verify on int-hub-test and hand off to Nebi | nic-test, nebi | nic-test#1, nebi#1 (issue) | Slice 7 | 8 |

Merge order: oci-mirror-pack#1 -> #2 -> #3 -> #4 -> #5 -> #7 -> #6 -> software-pack-dashboard#30 -> nic-test#1. Slices 3, 4 and 5 touch different templates and may be reviewed in parallel but merge in order.

---

## Slice 1: Bootstrap the repo, registries and CI
**Goal:** `nebari-dev/oci-mirror-pack` exists from the template with no template leftovers, its contracts and patterns registries, pack metadata, and green lint/test CI on an empty chart.
**Repos / branches:** oci-mirror-pack: `chore/bootstrap` (base: main)
**PRs:** oci-mirror-pack#1 "Bootstrap the OCI mirror pack" (links spec + plan in this repo)
**Depends on:** - (Chuck has approved creating the repo, or created it)
**Contracts touched:** NIC in-cluster CA, Distribution 5xx fallback, Upstream layout
**Docs updated:** docs/architecture/contracts.md (Distribution 5xx fallback; Upstream layout), docs/architecture/patterns.md (One `callers[]` list drives the server's NetworkPolicy ingress, each entry `namespace` + `podSelector`; at least one required, checked in templates not the schema; NetworkPolicy egress behind `networkPolicy.egress.enabled`: kube-dns rule, pack-specific rules, then `networkPolicy.egress.extra`; Restricted container security context from one helper, applied to every container; kind e2e driver `tests/e2e/kind-e2e.sh up|test|down`, pinned node image by digest, failure dump of pods, events and logs), docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md, docs/superpowers/plans/2026-11-30-oci-mirror-pack.md
**Advances journeys:** none (rationale: scaffolding, docs registries and CI with no runnable chart yet)
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| leftovers | `bash .github/scripts/check-template-leftovers.sh` | exit 0 |
| metadata | `bash chart/tests/check-pack-metadata.sh` | exit 0 |
| workflows | `uvx --from check-jsonschema check-jsonschema --builtin-schema vendor.github-workflows .github/workflows/*.y*ml` | ok |
| lint | `helm lint chart/` | 0 chart(s) failed |
| CI | PR checks `lint` and `test` | green |

**Evidence:** (local, 2026-11-30; helm v4, helm-unittest, kubeconform v0.8.0)
```text
== leftovers      No template leftovers.                                        rc=0
== metadata       Schema published; validating strictly ... ok -- validation done rc=0
== workflows      ok -- validation done                                         rc=0
== helm lint      1 chart(s) linted, 0 chart(s) failed ([INFO] icon is recommended) rc=0
== deterministic  deterministic                                                 rc=0
== kubeconform    Summary: 0 resource found ... Invalid: 0, Errors: 0           rc=0
== unittest       Charts: 1 passed, 1 total; Test Suites: 0                     rc=0
```
CI: pending on the PR.

### Task 1: Create the repo and strip the template

**Files:**
- Create (from template): repo `nebari-dev/oci-mirror-pack`
- Create: `AGENTS.md`, `CODEOWNERS`, `pack-metadata.yaml`, `.github/scripts/check-template-leftovers.sh`, `chart/Chart.yaml`, `chart/values.yaml` (empty map), `chart/templates/_helpers.tpl`, `chart/tests/check-pack-metadata.sh`, `chart/tests/deterministic.sh`, `docs/architecture/contracts.md`, `docs/architecture/patterns.md`, `docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md`, `docs/superpowers/plans/2026-11-30-oci-mirror-pack.md`
- Modify: `.gitignore` (add `CLAUDE.md`), `.github/workflows/{lint,test,release,add-to-project}.yaml`
- Delete: template examples, docs site, `docs.yml`, `docs-preview-cleanup.yml`, `build-images.yaml`, `test-integration.yaml` (replaced by `e2e.yaml` in Slice 2)

**Interfaces:**
- Produces: helpers `nebari-oci-mirror.name`, `.fullname`, `.chart`, `.labels`, `.selectorLabels`, `.serviceAccountName` (mem0-pack `_helpers.tpl` shape, `nebari-mem0` replaced by `nebari-oci-mirror`).

- [ ] **Step 1:** Controller only, after Chuck's go-ahead: `gh repo create nebari-dev/oci-mirror-pack --template nebari-dev/software-pack-template --private --clone` (visibility per Chuck). Clone into `~/devel/oci-mirror-pack`.
- [ ] **Step 2:** Copy `check-template-leftovers.sh` from mem0-pack and change its identifiers to the template's (`software-pack-template`, `my-pack`, and whatever the template's sample names are; read the template's README for the list). Run it: expected FAIL listing leftovers.
- [ ] **Step 3:** Remove the leftovers listed above, write `pack-metadata.yaml` (`name: oci-mirror-pack`, `display_name: OCI Mirror Pack`, `level: experimental`, `owner: dcmcand`, `deprecated: false`, `nebariapp_integration: none`, `scope.standalone-supported: yes`, `docs_site: false`, `demo_notes: "Experimental: prerelease charts only. Do not demo."`), `CODEOWNERS` (`* @dcmcand`), and `AGENTS.md` in mem0-pack's shape: what the repo is, the pack design constraints from the spec's Anti-goals, the contracts pointer line, and a Commands section matching the workflows.
- [ ] **Step 4:** Run the leftovers check and `check-pack-metadata.sh`: expected exit 0.
- [ ] **Step 5:** Copy the spec and this plan into `docs/superpowers/`. Write `docs/architecture/contracts.md` (mem0-pack table format) with rows for the NIC CA dependency (`unchanged`), the Distribution 5xx behavior (`unchanged (implicit)`, verified by `tests/e2e/run.sh missing-upstream` once Slice 2 lands) and the upstream layout (`unchanged (implicit)`). Write `docs/architecture/patterns.md` with the four promoted patterns, each with **Source** (mem0-pack paths from the spec) and **Confirmed:** 2026-11-30 (spec path).

### Task 2: CI workflows for lint and unit tests

**Files:**
- Modify: `.github/workflows/lint.yaml`, `.github/workflows/test.yaml`, `.github/workflows/add-to-project.yaml`
- Delete: `.github/workflows/release.yaml` (the template's; this pack's is added in Task 14)
- Create: `chart/tests/deterministic.sh` (copy mem0-pack's, chart path unchanged)

- [ ] **Step 1:** `lint.yaml` runs, in order: leftovers check, `check-pack-metadata.sh`, workflow schema check, `helm lint chart/`, `bash chart/tests/deterministic.sh`, `helm template test chart/ | kubeconform -strict -ignore-missing-schemas -summary`. Copy action pins and tool install steps from mem0-pack's `lint.yaml`.
- [ ] **Step 2:** `test.yaml` runs `helm unittest chart/` (helm-unittest v1.2.1). With no suites yet it must still pass.
- [ ] **Step 3:** No `release.yaml` in this slice: `pack-release.yaml@v1` releases on any `chart/Chart.yaml` change on `main`, so it would publish an incomplete chart at every merge. It is added in Task 14. `add-to-project.yaml` targets `https://github.com/orgs/nebari-dev/projects/22`.
- [ ] **Step 4:** Run every Validation row locally. Expected as in the table.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 2: A working mirror on filesystem storage with TLS
**Goal:** Installing the chart with `storage.type: filesystem` gives a TLS mirror on 443 that pixi installs through cold, falls back from when down or missing content, and that refuses pushes and deletes, proven in kind.
**Repos / branches:** oci-mirror-pack: `feat/filesystem-mirror` (base: main)
**PRs:** oci-mirror-pack#2 "Run registry:3 as a TLS pull-through mirror on filesystem storage"
**Depends on:** Slice 1
**Contracts touched:** Mirror endpoint, Mirror trust, Chart values, pixi mirrors entry, Distribution 5xx fallback
**Docs updated:** docs/architecture/contracts.md, docs/dependencies.md
**Advances journeys:** 1, 3, 4, 5
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| unit | `helm unittest chart/` | all suites pass |
| render | `bash chart/tests/deterministic.sh` | identical |
| e2e | `bash tests/e2e/kind-e2e.sh` with `STORAGE=filesystem` and cases `cold mirror-down missing-upstream push-refused` | each case prints `PASS <case>`, exit 0 |
| CI | PR checks lint, test, e2e | green |

**Evidence:** (local, 2026-11-30)
```text
== unit           Test Suites: 7 passed, 7 total; Tests: 35 passed, 35 total
== rollout        config changes roll the pod
== deterministic  deterministic
== lint values    1 chart(s) linted, 0 chart(s) failed
== lint bare      1 chart(s) linted, 0 chart(s) failed (INFO: funcMap fail on default s3, lint mode)
== kubeconform    6 resources found - Valid: 5, Invalid: 0, Errors: 0, Skipped: 1 (Certificate CRD)
== e2e            STORAGE=filesystem bash tests/e2e/kind-e2e.sh  (fresh cluster, rc=0)
PASS cold
PASS mirror-down
PASS missing-upstream
PASS push-refused
   (after review fixes, mirror namespace enforcing restricted PSA; blob delete also 405 UNSUPPORTED;
    mutation RELEASE=no-such-release -> FAIL push-refused, FAIL cold)
   upload: 405 {"errors":[{"code":"UNSUPPORTED","message":"The operation is unsupported."}]}
   delete: 405 {"errors":[{"code":"UNSUPPORTED","message":"The operation is unsupported."}]}
   missing-upstream: package blobs 500, repodata manifests 404 (registry log)
```
CI: pending on the PR.

### Task 3: Chart core templates

**Files:**
- Create: `chart/values.yaml`, `chart/values.schema.json`, `chart/templates/{configmap,deployment,service,certificate,serviceaccount,pvc}.yaml`, `chart/templates/NOTES.txt`
- Modify: `chart/templates/_helpers.tpl`
- Test: `chart/tests/{configmap,deployment,service,certificate,serviceaccount,pvc,schema}_test.yaml`, `chart/tests/required-values.yaml`

**Interfaces:**
- Consumes: Task 1 helpers.
- Produces: helpers `nebari-oci-mirror.image` (`<repository>:<tag>@<digest>`), `.serviceHost` (`<fullname>.<Release.Namespace>.svc`), `.config` (Distribution YAML), `.containerSecurityContext` (arg: UID int), `.validate`. Values tree exactly as the spec's "Data models and types" block. ConfigMap `<fullname>-config` key `config.yml`; Secret `<fullname>-tls`; PVC `<fullname>-data`.

- [ ] **Step 1: Write failing suites.** Assertions, one `it` each:
  - `deployment_test.yaml`: `spec.replicas == 1`; `spec.strategy.type == Recreate`; image `docker.io/library/registry:3.1.2@sha256:` prefix; container port 5000; the container `securityContext` equals the Global Constraints block; pod `securityContext.fsGroup == 65532`; volumes `config`, `tls` (secretName `<fullname>-tls`), `tmp` (emptyDir) mounted at `/etc/distribution`, `/etc/distribution/tls`, `/tmp`; `data` is `persistentVolumeClaim.claimName: <fullname>-data` for filesystem; readiness and startup probes `httpGet` `/v2/` port 5000 scheme `HTTPS`; annotation `checksum/config` present, and differs between a render with `upstream.url: https://ghcr.io` and one with `https://quay.io` (Review Focus 1); `serviceAccountName == <fullname>`.
  - `configmap_test.yaml`: `config.yml` parsed contains `http.addr: :5000`, `http.tls.certificate: /etc/distribution/tls/tls.crt`, `proxy.remoteurl: https://ghcr.io`, `proxy.ttl: 168h`, `storage.delete.enabled: true`, `storage.redirect.disable: true`, `storage.filesystem.rootdirectory: /var/lib/registry` when filesystem; no `http.secret` key.
  - `service_test.yaml`: port 443 name `https` targetPort 5000, ClusterIP.
  - `certificate_test.yaml`: `issuerRef` `{name: nebari-ca-issuer, kind: ClusterIssuer}`; `secretName: <fullname>-tls`; dnsNames exactly `[<fullname>.<ns>.svc, <fullname>.<ns>.svc.cluster.local]`; no `ipAddresses`. With release name `a-very-long-release-name-that-pushes-the-fullname-past-the-limit` the first dnsName equals `<Service metadata.name>.<ns>.svc` (Review Focus 2).
  - `pvc_test.yaml`: rendered only for filesystem without `existingClaim`; size `50Gi` default; `storageClassName` omitted when empty.
  - `schema_test.yaml`: unknown top-level key fails; `cache.ttl: 0` (int) fails; `cache.ttl: "0"` passes; `cache.ttl: "7d"` fails (Go durations have no `d`); `storage.type: gcs` fails (Review Focus 3).
- [ ] **Step 2:** `helm unittest chart/`: expected FAIL (templates missing).
- [ ] **Step 3:** Implement the templates and helpers. `cache.ttl` schema: `{"type":"string","pattern":"^(0|([0-9]+(\\.[0-9]+)?(ns|us|µs|ms|s|m|h))+)$"}`. Container command: `["/bin/sh","-c","sha256sum /etc/distribution/tls/tls.crt > /tmp/served-cert.sha256 && exec registry serve /etc/distribution/config.yml"]` (the liveness probe that reads it arrives in Task 11). `NOTES.txt` prints the pixi `[mirrors]` block from the spec with `.serviceHost`. S3 values exist in the schema but the s3 config branch is Task 6; `.validate` fails the render for `storage.type: s3` with "S3 storage is not implemented yet" until then.
- [ ] **Step 4:** `helm unittest chart/` and `bash chart/tests/deterministic.sh`: expected PASS.
- [ ] **Step 5:** Resolve the `registry:3.1.2` index digest (`docker buildx imagetools inspect registry:3.1.2`), check advisories (GitHub advisories for distribution/distribution, `trivy image` on the digest), and record image, digest, release date and advisory result in `docs/dependencies.md`.

### Task 4: kind e2e harness and filesystem journeys

**Files:**
- Create: `tests/e2e/kind-e2e.sh`, `tests/e2e/run.sh`, `tests/e2e/kind-config.yaml`, `tests/e2e/ci-values.yaml`, `tests/e2e/manifests/test-ca.yaml`, `tests/e2e/fixtures/env/{pixi.toml,pixi.lock}`, `.github/workflows/e2e.yaml`, `dev/Makefile`
- Modify: `AGENTS.md` (Commands), `docs/architecture/contracts.md`

**Interfaces:**
- Consumes: Task 3 chart; values `storage.type`, `upstream.url`.
- Produces: `kind-e2e.sh [up|test|down]` (env `STORAGE=filesystem|s3`, `KEEP_CLUSTER=1`); `run.sh <case>...` printing `PASS <case>` or `FAIL <case>: <reason>` and exiting non-zero on any failure; shell function `pixi_install <namespace> <node> <mirrors-toml-array> [--expect-fail]` in `run.sh` that runs the pinned pixi image as a pod on `<node>` in `<namespace>`, mounting `nebari-trust-bundle` at `/etc/nebari/trust`, setting `SSL_CERT_FILE=/etc/nebari/trust/ca-certificates.crt` and `PIXI_CACHE_DIR=/tmp/pixi-cache` (empty each run), writing `.pixi/config.toml` with `[mirrors] "https://conda.anaconda.org/conda-forge" = <array>`, running `pixi install --frozen`, and returning its exit code. Namespaces: release in `mirror`, caller `client-a`, non-caller `client-b`. Cluster `oci-mirror-e2e`.

- [ ] **Step 1:** Fixture: `pixi.toml` (channels `conda-forge`, platforms `linux-64`, dependencies `libzlib` and `tzdata`) and its `pixi.lock`, generated once with the pinned pixi image and committed.
- [ ] **Step 2:** `kind-config.yaml`: 1 control plane, 2 workers, node image `kindest/node:v1.35.8@sha256:07b2536e30b803ed61d1677a79df6115f798ce64c80f9e22f6ed45afd09323c0`. `kind-e2e.sh up`: create or reuse the cluster; install cert-manager v1.17.2 and trust-manager v0.22.1 (Helm, images by digest); apply `test-ca.yaml`: a self-signed issuer, a root CA Certificate with the NIC name constraints (permitted DNS `svc`, `svc.cluster.local`; all IP ranges excluded), a `ClusterIssuer` named `nebari-ca-issuer`, and a trust-manager `Bundle` named `nebari-trust-bundle` (target key `ca-certificates.crt`, sources: default CAs and the root); create namespaces; `helm install` the chart in `mirror` with `ci-values.yaml` (`storage.type` from `$STORAGE`, `callers: [{namespace: client-a}]`). Failure dump as mem0-pack's `kind-e2e.sh`.
- [ ] **Step 3: Write the cases in `run.sh`** with these exact assertions (`M=oci://<fullname>.mirror.svc/channel-mirrors/conda-forge`, `CF=https://conda.anaconda.org/conda-forge`):
  - `cold`: empty storage; `pixi_install client-a worker ["$M"]` exits 0 (mirror only, so packages must come through it); the registry log has a fetch of each package digest in the lockfile from upstream; each digest's blob `data` file exists under `rootdirectory`.
  - `mirror-down`: scale the Deployment to 0; `pixi_install client-a worker ["$M","$CF"]` exits 0; then `["$M"]` alone with `--expect-fail`; scale back to 1 and wait Ready.
  - `missing-upstream`: `["oci://<host>/channel-mirrors/no-such-channel","$CF"]` exits 0; the registry log shows a 500 for a `no-such-channel` path; `["oci://<host>/channel-mirrors/no-such-channel"]` alone `--expect-fail`.
  - `push-refused`: from a pinned curl image in `client-a`, `POST https://<host>/v2/channel-mirrors/conda-forge/noarch/tzdata/blobs/uploads/` and `DELETE .../manifests/<a digest from the lockfile's tzdata tag>` each return a non-2xx with `"code":"UNSUPPORTED"` in the body; the count of files under `rootdirectory` before equals after.
- [ ] **Step 4:** `KEEP_CLUSTER=1 STORAGE=filesystem bash tests/e2e/kind-e2e.sh` with `run.sh cold mirror-down missing-upstream push-refused`: expected four `PASS` lines. Any FAIL is investigated, not retried.
- [ ] **Step 5:** `e2e.yaml` as mem0-pack's (kind v0.33.0 with sha256 check, helm v4.3.2, kubectl v1.35.10), paths `chart/**`, `tests/e2e/**`, the workflow; matrix `storage: [filesystem]` (Slice 3 adds `s3`). Update the contracts rows for Mirror endpoint, Mirror trust, Chart values, pixi mirrors entry (all `new`), and set the 5xx row's Verified by to the `missing-upstream` case.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 3: Bounded, shared storage: S3 and age-based cleanup
**Goal:** The cache lives in S3 (under `/<namespace>/<release>`, with IRSA, Pod Identity or static keys) or on a PVC, a pod on the other node installs from it with the upstream unreachable, and stored content older than a set age is removed and re-fetched on demand, so storage stays bounded.
**Repos / branches:** oci-mirror-pack: `feat/s3-storage` (base: main)
**PRs:** oci-mirror-pack#3 "Store the cache in S3 and bound it by age"
**Depends on:** Slice 2
**Contracts touched:** Chart values, Storage layout, Mirror endpoint
**Docs updated:** docs/architecture/contracts.md, docs/dependencies.md, docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md
**Advances journeys:** 1, 2, 5
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| unit | `helm unittest chart/` | pass |
| e2e | `STORAGE=s3 bash tests/e2e/kind-e2e.sh` (all cases) | every case `PASS`, including `cold warm push-refused expired` |
| e2e fs | `STORAGE=filesystem bash tests/e2e/kind-e2e.sh` (all cases) | every case `PASS`, including `warm expired cleanup` |
| CI | e2e matrix `filesystem`, `s3` | green |

**Evidence:** (local, 2026-11-30, fresh cluster per backend)
```text
== unit           helm unittest chart/: 8 suites, 57 tests pass; config-rollout, deterministic: pass (after PR #3 review fixes)
== e2e fs         STORAGE=filesystem bash tests/e2e/kind-e2e.sh  rc=0
PASS cold / PASS warm / PASS expired / PASS cleanup / PASS mirror-down / PASS missing-upstream / PASS push-refused
== e2e s3         STORAGE=s3 bash tests/e2e/kind-e2e.sh  rc=0
PASS cold / PASS warm / PASS expired / SKIP cleanup (bucket lifecycle rule) / PASS mirror-down / PASS missing-upstream / PASS push-refused
```
CI: pending on the PR.

Amendment (2026-11-30, PR #2 review): Distribution's TTL expiry removes only link files, so it never frees storage. Chuck chose plain age-based cleanup: the proxy TTL is fixed at `"0"` (no scheduler, no `/scheduler-state.json`), the in-memory blob-descriptor cache is off (a missing data file then always reads as a miss and is re-fetched, `registry/handlers/app.go:335-340`, `registry/proxy/proxyblobstore.go:71-77`), a sidecar deletes blob data older than `cache.cleanup.maxAgeMinutes` on filesystem storage, and an S3 lifecycle rule does the same on S3 (set by the admin, documented in Slice 6).

### Task 5: Pick and wire the S3-compatible test server

**Files:**
- Create: `tests/e2e/manifests/s3.yaml`
- Modify: `tests/e2e/kind-e2e.sh`, `docs/dependencies.md`

**Interfaces:**
- Produces: in-cluster S3 at `http://s3.s3.svc:8333` (namespace `s3`), bucket `oci-mirror`, Secret `s3-keys` in `mirror` with keys `access-key`, `secret-key`; `kind-e2e.sh` function `bucket_ls <prefix>` listing object keys.

- [ ] **Step 1:** Check whether MinIO still publishes community images. Use SeaweedFS (`chrislusf/seaweedfs`, `weed server -s3`) pinned by digest unless it fails with Distribution's S3 driver, then Garage; record the choice and the reason in `docs/dependencies.md`.
- [ ] **Step 2:** `kind-e2e.sh up` with `STORAGE=s3` deploys it, creates the bucket and the Secret. `bucket_ls /` returns an empty list on a fresh cluster.

### Task 6: S3 storage in the chart

**Files:**
- Modify: `chart/templates/_helpers.tpl` (`.config`, `.validate`, new `.rootDirectory`), `chart/templates/deployment.yaml`, `chart/values.schema.json`, `tests/e2e/ci-values.yaml`
- Test: `chart/tests/configmap_test.yaml`, `chart/tests/deployment_test.yaml`, `chart/tests/schema_test.yaml`, `chart/tests/storage-layout_test.yaml`

**Interfaces:**
- Produces: helper `nebari-oci-mirror.rootDirectory` → `storage.s3.rootDirectory` or `/<Release.Namespace>/<Release.Name>`.

- [ ] **Step 1: Failing tests.**
  - configmap: `storage.s3` has `bucket`, `region`, `regionendpoint` (only when set), `forcepathstyle`, `rootdirectory: /mirror/test` for release `test` in namespace `mirror`; no `accesskey`/`secretkey` keys ever.
  - deployment: `auth: staticKeys` adds env `REGISTRY_STORAGE_S3_ACCESSKEY` and `REGISTRY_STORAGE_S3_SECRETKEY` from `existingSecret` keys `access-key`, `secret-key`; `irsa` and `podIdentity` add no such env; `data` volume is an emptyDir with `sizeLimit: 1Gi` for s3.
  - validate: `type: s3` without `bucket` fails with a message naming `storage.s3.bucket`; `auth: staticKeys` without `existingSecret` fails naming it.
  - schema: `rootDirectory: foo` fails; `rootDirectory: /foo/` fails; `/foo` passes (Review Focus 4).
  - storage-layout: two releases `a` and `b` in one namespace render different `rootdirectory` values.
- [ ] **Step 2:** Run: FAIL. **Step 3:** Implement; remove the "not implemented" guard. **Step 4:** Run: PASS.

### Task 7: Age-based cleanup in the chart

**Files:**
- Modify: `chart/templates/_helpers.tpl` (`.config`), `chart/templates/deployment.yaml`, `chart/values.yaml`, `chart/values.schema.json`, `chart/tests/config-rollout.sh`, `tests/e2e/ci-values.yaml`
- Test: `chart/tests/configmap_test.yaml`, `chart/tests/deployment_test.yaml`, `chart/tests/schema_test.yaml`

**Interfaces:**
- Produces: values `cache.cleanup.maxAgeMinutes` (int, default 10080 = 7 days, minimum 1) and `cache.cleanup.intervalMinutes` (int, default 60, minimum 1), replacing `cache.ttl`. Container `cleanup` (filesystem only) in the registry pod.

- [ ] **Step 1: Failing tests.**
  - configmap: `proxy.ttl` is `"0"` regardless of values; no `storage.cache` section.
  - schema: `cache.ttl` is rejected (unknown key); `cache.cleanup.maxAgeMinutes: 0` and `"7d"` are rejected.
  - deployment, filesystem: a second container `cleanup` from the same image, restricted security context, mounting `data` at `/var/lib/registry`, command running `find /var/lib/registry/docker/registry/v2/blobs -type f -name data -mmin +<maxAgeMinutes> -delete` every `<intervalMinutes>` minutes; s3: no `cleanup` container.
- [ ] **Step 2:** Run: FAIL. **Step 3:** Implement. `config-rollout.sh` swaps its `cache.ttl` render for `upstream.url` only (the ttl no longer exists). **Step 4:** Run: PASS.

### Task 8: S3, warm and cleanup journeys in kind

**Files:**
- Modify: `tests/e2e/run.sh`, `tests/e2e/ci-values.yaml`, `.github/workflows/e2e.yaml`, `docs/architecture/contracts.md`

- [ ] **Step 1:** `cold` under `STORAGE=s3` asserts via `bucket_ls /mirror/<release>/docker/registry/v2/blobs/` that each lockfile digest is stored.
- [ ] **Step 2:** `warm` case: requires `cold` first in the same run; restart the registry (it must reach the upstream to start, `registry/proxy/proxyauth.go:76`), then apply a test NetworkPolicy cutting its egress to all but DNS and the test S3, and check ghcr.io is unreachable from the pod; `pixi_install client-a <other worker> ["$M"]` exits 0 (mirror only, so bytes came from storage); remove the test policy. (Amended: pointing `upstream.url` at an unreachable host makes the registry crash-loop at startup.)
- [ ] **Step 3:** `push-refused` under S3 counts objects with `bucket_ls`.
- [ ] **Step 4:** `expired` case (both backends): after `cold`, delete each fixture blob's `data` object out of band (filesystem: `rm` in the registry pod; s3: delete the object in the bucket), leaving its link, and check it is gone; `pixi_install client-a <worker> ["$M"]` (mirror only) exits 0 and the data is stored again. This is what an S3 lifecycle rule or the sidecar produces.
- [ ] **Step 5:** `cleanup` case (filesystem): with `cache.cleanup.intervalMinutes: 1` in `ci-values.yaml`, set one stored blob's mtime to 30 days ago (`touch -d`) in the registry pod; within 3 minutes the file is gone and a fresh one is untouched.
- [ ] **Step 6:** Run both storage modes per Validation. Add `s3` to the e2e matrix. Add the Storage layout row (`new`) to contracts.md, update the Mirror endpoint row (no TTL; age-based removal), and remove the storage-growth open issue.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 4: NetworkPolicy
**Goal:** Only namespaces listed in `callers` can reach the mirror, and its egress is limited to DNS, public 443, the Pod Identity agent when used, and `extra`.
**Repos / branches:** oci-mirror-pack: `feat/networkpolicy` (base: main)
**PRs:** oci-mirror-pack#4 "Admit only listed callers and limit egress"
**Depends on:** Slice 2
**Contracts touched:** Chart values, Mirror endpoint
**Docs updated:** docs/architecture/contracts.md
**Advances journeys:** 6
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| unit | `helm unittest chart/` | pass |
| e2e | `bash tests/e2e/kind-e2e.sh` with all cases so far plus `netpol` | all `PASS` |

**Evidence:** (local, 2026-11-30, fresh cluster per backend, chart NetworkPolicy enforced by kind's kube-network-policies)
```text
== unit           helm unittest chart/: 9 suites, 70 tests pass; deterministic, config-rollout: pass; kubeconform 6 valid
== e2e fs         rc=0: PASS cold warm expired cleanup mirror-down missing-upstream push-refused netpol
== e2e s3         rc=0: PASS cold warm expired mirror-down missing-upstream push-refused netpol; SKIP cleanup
   netpol: client-a curl rc=0 (caller), client-b curl rc=28 (timed out)
```
CI: pending on the PR.

### Task 9: NetworkPolicy template

**Files:**
- Create: `chart/templates/networkpolicy.yaml`
- Modify: `chart/templates/_helpers.tpl` (`.validate`), `chart/values.schema.json`
- Test: `chart/tests/networkpolicy_test.yaml`

- [ ] **Step 1: Failing tests.**
  - ingress: one `from` entry per caller; entry `{namespace: client-a}` renders only a `namespaceSelector` on `kubernetes.io/metadata.name: client-a`; `{namespace: client-a, podSelector: {}}` renders the same admission (whole namespace); `{namespace: x, podSelector: {matchLabels: {app: y}}}` renders both selectors in one peer (Review Focus 5); port TCP 5000.
  - `networkPolicy.enabled: true` with `callers: []` fails the render; `enabled: false` with no callers renders no NetworkPolicy.
  - egress: kube-dns UDP/TCP 53; TCP 443 to `0.0.0.0/0` with the four `except` ranges by default; `storage.s3.auth: podIdentity` adds TCP 80 to `169.254.170.23/32`, other auth modes do not; `egress.extra` appended verbatim; `egress.enabled: false` drops `Egress` from `policyTypes`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement in mem0-pack's `networkpolicy.yaml` shape. **Step 4:** PASS.

### Task 10: netpol journey

**Files:**
- Modify: `tests/e2e/run.sh`, `tests/e2e/ci-values.yaml` (egress extra for the in-cluster S3: namespace `s3`, TCP 8333)

- [ ] **Step 1:** `netpol` case: from `client-b`, a TCP connect to `<host>:443` with a 5 s timeout fails; from `client-a`, the same connect succeeds.
- [ ] **Step 2:** Re-run every earlier case with the policy on (it is on by default): all `PASS`, proving egress allows ghcr.io, its blob host and the test S3. `warm` must change first: its test-only egress-cut policy cannot subtract from the chart's own policy (NetworkPolicies add up), so it narrows the chart's policy instead (`helm upgrade --reuse-values --set-json 'networkPolicy.egress.upstreamCIDRs=[]'`, which does not change `checksum/config`) and restores it afterwards.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 5: Certificate renewal restart
**Goal:** When cert-manager renews the serving certificate, the container restarts onto it without anyone acting.
**Repos / branches:** oci-mirror-pack: `feat/cert-reload` (base: main)
**PRs:** oci-mirror-pack#5 "Restart the mirror onto a renewed certificate"
**Depends on:** Slice 2
**Contracts touched:** Mirror trust
**Docs updated:** docs/architecture/contracts.md
**Advances journeys:** 7
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| unit | `helm unittest chart/` | pass |
| e2e | `bash tests/e2e/kind-e2e.sh` with `cert-renewal` | `PASS cert-renewal` |

**Evidence:** (local, 2026-11-30, fresh cluster per backend)
```text
== unit      helm unittest chart/: 73 tests pass; deterministic: pass
== e2e fs    rc=0: all cases PASS, including cert-renewal (after PR #5 review: 0 restarts before, exactly 1 after, caused by the probe)
             renewal: serial 5ED501A7B07AD46E2DC4A1CF2A0ED68F -> 8F20DD7926E96DCCE505F4E6DFD699DE, registry restarts 0 -> 1
== e2e s3    rc=0: all cases PASS (cleanup SKIP), including cert-renewal
             renewal: serial 7677AC1C8D067F6200BC37EAAAD7F0D6 -> 6F0E7D26B236ED8784216C714D131531, registry restarts 0 -> 1
```
CI: pending on the PR.

### Task 11: Liveness probe and renewal journey

**Files:**
- Modify: `chart/templates/deployment.yaml`, `tests/e2e/run.sh`, `docs/dependencies.md` (the pinned openssl test image). (Shipped without `cmctl`: the renewal is forced by deleting the Secret, which the spec allowed.)
- Test: `chart/tests/deployment_test.yaml`

- [ ] **Step 1: Failing test:** liveness probe is `exec` `["/bin/sh","-c","sha256sum -c -s /tmp/served-cert.sha256"]`, `periodSeconds: 20`, `failureThreshold: 3`.
- [ ] **Step 2:** FAIL. **Step 3:** Add the probe. Confirm in the pinned image that `sha256sum -c -s` exists: `docker run --rm --entrypoint sh registry:3.1.2@<digest> -c 'sha256sum --help 2>&1 | grep -- -s'`. **Step 4:** PASS.
- [ ] **Step 5:** `cert-renewal` case: record the served serial (`openssl s_client -connect <host>:443 -servername <host>` from a pinned image in `client-a`) and the container `restartCount`; delete Secret `<fullname>-tls` so cert-manager reissues it (new key and serial; `cmctl renew` was the alternative); wait up to 5 min until `restartCount` increases; assert the served serial equals the serial in the updated Secret and differs from the old one; `pixi_install client-a worker ["$M"]` exits 0.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 6: Bound storage with the proxy TTL
**Goal:** Cached content expires through Distribution's proxy TTL, which deletes the blob data itself, so storage stays bounded on every backend with no admin lifecycle rule, proven by an e2e case.
**Repos / branches:** oci-mirror-pack: `feat/proxy-ttl` (base: main)
**PRs:** oci-mirror-pack#7 "Bound storage with the proxy TTL"
**Depends on:** Slice 5
**Contracts touched:** Chart values, Storage layout, Mirror endpoint, Distribution TTL expiry
**Docs updated:** docs/architecture/contracts.md, docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md, AGENTS.md
**Advances journeys:** none (rationale: replaces the storage-bounding mechanism; no journey's capability changes, the expiry e2e case proves the new mechanism)
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| unit | `helm unittest chart/` | pass |
| e2e fs | `STORAGE=filesystem bash tests/e2e/kind-e2e.sh` | every case PASS, including `ttl-expiry` |
| e2e s3 | `STORAGE=s3 bash tests/e2e/kind-e2e.sh` | every case PASS, including `ttl-expiry` |
| CI | e2e matrix | green |

**Evidence:** (local, 2026-11-30, fresh cluster per backend)
```text
== unit      helm unittest chart/: 70 tests pass; config-rollout (upstream.url, cache.ttl), deterministic: pass
== e2e fs    rc=0: PASS cold warm expired ttl-expiry mirror-down missing-upstream push-refused netpol cert-renewal
== e2e s3    rc=0: PASS cold warm expired ttl-expiry mirror-down missing-upstream push-refused netpol cert-renewal
```
CI: pending on the PR.

Amendment (2026-11-30, PR #6 docs check): the PR #2 review's claim that TTL expiry frees no storage was wrong. The expiry callback calls `blobs.Delete` (link) and then `v.RemoveBlob` (`registry/proxy/proxyregistry.go:83-91`), which deletes the blob data (`registry/storage/vacuum.go:32-50`). Chuck chose to switch back to the proxy TTL (option B) and to prove expiry with an e2e case.

### Task 12: Proxy TTL in the chart

**Files:**
- Modify: `chart/templates/_helpers.tpl` (`.config`, drop `.cleanupCommand`), `chart/templates/deployment.yaml` (drop the `cleanup` sidecar), `chart/values.yaml`, `chart/values.schema.json`, `chart/tests/config-rollout.sh`
- Test: `chart/tests/configmap_test.yaml`, `chart/tests/deployment_test.yaml`, `chart/tests/schema_test.yaml`

**Interfaces:**
- Produces: value `cache.ttl` (quoted Go duration, default `"168h"`, `"0"` never expires), replacing `cache.cleanup.*`.

- [ ] **Step 1: Failing tests.** configmap: `proxy.ttl` follows `cache.ttl` (default `"168h"`); `storage.delete.enabled: true` (expiry deletes need it); still no `storage.cache` section. deployment: one container only, on both backends. schema: `cache.ttl` must be a quoted Go duration (bare number and `7d` rejected); `cache.cleanup` rejected.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS. `config-rollout.sh` checks `cache.ttl` changes roll the pod.

### Task 13: ttl-expiry journey

**Files:**
- Modify: `tests/e2e/run.sh`, `tests/e2e/ci-values.yaml`, `AGENTS.md`, `docs/architecture/contracts.md`, the spec

- [ ] **Step 1:** Storage counts and resets look only under `docker/` (the scheduler keeps `scheduler-state.json` at the storage root).
- [ ] **Step 2:** `ttl-expiry` case (both backends): `helm upgrade --reuse-values --set cache.ttl=1m` (rolls the pod), empty the cache, install through the mirror alone, check each fixture blob is stored, wait up to 3 minutes, check each blob's data is gone and the registry logged `Deleting blob`; then restore `cache.ttl`. Replaces `cleanup`. `expired` (data deleted out of band is re-fetched) stays.
- [ ] **Step 3:** Contracts: Chart values (`cache.ttl`), Storage layout, Mirror endpoint (expiry), and an implicit row "Distribution TTL expiry" (`blobs.Delete` then `RemoveBlob`; skipped if the link is already gone) verified by `ttl-expiry`; remove the "blob layout and re-fetch" row's cleanup consumers. Spec: record the reversal.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 7: Install docs, examples, first release and dashboard row
**Goal:** An admin can install the pack from the README and the examples, the first prerelease chart is published, and the dashboard lists the pack.
**Repos / branches:** oci-mirror-pack: `docs/install-guide` (base: main); software-pack-dashboard: `add-oci-mirror-pack` (base: main)
**PRs:** oci-mirror-pack#6 "Install guide, examples and first release"; software-pack-dashboard#30 "Track oci-mirror-pack"
**Depends on:** Slice 6
**Contracts touched:** pixi mirrors entry
**Docs updated:** README.md, examples/nebari-values.yaml, examples/argocd-app.yaml, docs/architecture/contracts.md
**Advances journeys:** none (rationale: docs and release packaging; journeys are proven by slices 2-6 and 8)
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| wiring | `bash chart/tests/values-wiring.sh` | every value in values.yaml appears in the README table and every README value exists |
| lint | `helm lint chart/ -f examples/nebari-values.yaml` | 0 failed |
| release | after merge, `gh release view nebari-oci-mirror-0.1.0-alpha.1 -R nebari-dev/oci-mirror-pack` | prerelease exists; helm-repository PR opened |
| dashboard | dashboard repo's own CI | green |

**Evidence:** (local, 2026-11-30)
```text
== wiring        bash chart/tests/values-wiring.sh -> PASS (mutation: deleting affinity from values.yaml -> FAIL "README table lists values the chart does not have: affinity")
== lint          helm lint chart/ -f examples/nebari-values.yaml -> 0 failed
== unit          helm unittest chart/ -> 71 passed; deterministic, workflow schema: pass
== dashboard     python -m pytest tests/ (software-pack-dashboard#30) -> 59 passed
== release       after merge: checked below
```

### Task 14: README, examples and wiring check

**Files:**
- Create: `README.md` (replace), `examples/nebari-values.yaml`, `examples/argocd-app.yaml`, `chart/tests/values-wiring.sh` (from mem0-pack)
- Create: `.github/workflows/release.yaml`: calls `nebari-dev/.github/.github/workflows/pack-release.yaml@v1` with `chart-path: chart`, `chart-name: nebari-oci-mirror`, no `tag-paths`, `secrets: NEBARI_HELM_REPO_TOKEN`, triggered on `chart/Chart.yaml` changes on `main`. Ask Chuck before merging the PR that adds it: that merge publishes the first release.
- Modify: `chart/Chart.yaml` (version `0.1.0-alpha.1`), `.github/workflows/test.yaml` (add wiring check), `AGENTS.md` (drop the "no release workflow yet" note)

- [ ] **Step 1:** Add `values-wiring.sh` and the test step; run: FAIL (README has no values table).
- [ ] **Step 2:** Write the README sections the spec's Decided design item 6 lists, in that order, plus the S3 requirements for each auth mode (bucket policy actions `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject`, `s3:ListBucket`, `s3:ListBucketMultipartUploads`, `s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`; the Pod Identity association for ServiceAccount `<fullname>`), and the EKS NetworkPolicy note (VPC CNI policy agent, NIC #801), and the egress notes from PR #4 review: a narrowed `upstreamCIDRs` must cover the blob redirect host (`pkg-containers.githubusercontent.com`, GitHub `web` meta ranges, not `packages`), and private STS/S3 interface endpoints, private S3-compatible stores and HTTPS proxies need `networkPolicy.egress.extra`; the policy covers the Pod Identity agent on IPv4 and IPv6, and the upstream rule is IPv4 only. Also: `storage.s3.region` is always required (any value for S3-compatible stores), and on AWS without `regionEndpoint` the region must be one aws-sdk-go v1.55.5 knows (newer regions such as `mx-central-1` need `regionEndpoint` set to the regional S3 endpoint). Storage bounding (after the Slice 6 reversal): `cache.ttl` (default 7 days) expires cached blobs and Distribution deletes their data on every backend, so no lifecycle rule is needed; one release per storage location, because of `scheduler-state.json`. Also the PR #6 docs-check fixes: "late" packages get 404 from the registry (fallback on 404 not verified; say so), drop the unmeasured "15 s", scope "cannot alter installs" to lockfile installs, complete the Pod Identity (agent add-on, trust policy) and IRSA (audience condition) steps, and restrict `workflow_dispatch` to `main`. `examples/nebari-values.yaml`: S3 with `podIdentity`, callers `javo-apps` and Nebi's namespace. `examples/argocd-app.yaml` as mem0-pack's.
- [ ] **Step 3:** Run wiring and lint: PASS.

### Task 15: Dashboard row

**Files:**
- Modify: in `nebari-dev/software-pack-dashboard`, the pack list file its README names

- [ ] **Step 1:** Add the row following the existing entries; run that repo's checks locally if it documents them.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.

---

## Slice 8: Verify on int-hub-test and hand off to Nebi
**Goal:** The released chart runs on int-hub-test with real S3 through Pod Identity, journeys hold there, and Nebi has an issue to adopt it.
**Repos / branches:** nic-test: `add-oci-mirror` (base: main); nebi: issue only
**PRs:** nic-test#1 "Deploy oci-mirror-pack to int-hub-test"; nebi#1 (issue) "Use the cluster OCI mirror for pixi"
**Depends on:** Slice 7
**Contracts touched:** none
**Docs updated:** none
**Advances journeys:** 8
**Validation:**
| Step | Command / action | Expected |
|---|---|---|
| deploy | ArgoCD app for the chart in `dcmcand/nic-test` `clusters/int-hub-test` synced | Healthy |
| journeys | journeys 1, 2 (pods pinned to each node), 3, 4, 5 by hand; 6 once NIC #801 is deployed | transcripts pasted into the Journeys Evidence column |

**Evidence:** 2026-12-01, see the Journeys block row 8. Deploy: Argo CD Application `oci-mirror` in dcmcand/nic-test (ef3d531), Synced and Healthy; AWS prerequisites from `deploy/aws` (10 resources, state in the NIC state bucket). The temporary test namespaces were deleted and the test caller removed (nic-test 8cb6390). Journey 3 used a non-caller namespace instead of scaling the Deployment to 0 (Argo CD self-heal would undo that), so it shows fallback when the mirror is unreachable.

### Task 16: Deploy and verify

- [ ] **Step 1:** Prerequisite (Chuck): `tofu apply` in `deploy/aws/` (added after Slice 7 at Chuck's request) creates the S3 bucket, the IAM role and the Pod Identity association for ServiceAccount `<fullname>` in the chosen namespace. Do not start until Chuck confirms it exists. Then check on AWS what the mocked tofu tests cannot: as the role, `aws s3api get-object` of a missing key under the prefix answers 404 NoSuchKey (not 403), and the registry's first S3 write succeeds on the bucket-owner-enforced bucket (Distribution sends `x-amz-acl: private`).
- [ ] **Step 2:** Controller, after asking: add an ArgoCD Application in `dcmcand/nic-test` under `clusters/int-hub-test` from `examples/argocd-app.yaml`, values for the real bucket and region.
- [ ] **Step 3:** Run journeys by hand with the same commands `run.sh` uses, pasting transcripts and `aws s3 ls` listings. Journey 6 waits for #801 on that cluster; if it is not deployed, record that explicitly, not as passed.
- [ ] **Step 4:** Draft the nebi issue (pixi pinned at v0.82.1 in `internal/pixi/installer.go`; the `[mirrors]` entry and trust bundle it needs), show it to Chuck, and file it only after approval; add it to project 22.

**Checkpoint (controller, after the last task; implementers ignore):** run validation, paste evidence, open PR(s), STOP for go-ahead.
