# AGENTS.md

This file provides guidance to coding agents working with code in this repository.

## What this repo is

The OCI mirror Nebari software pack. It runs CNCF Distribution (`registry:3`) in proxy mode as a
read-only, in-cluster pull-through cache of one upstream OCI registry (default `https://ghcr.io`),
stored in S3 or on a PVC, served over TLS on Service port 443. Its first use is as a conda-forge
mirror for pixi (`oci://<service>.<namespace>.svc/channel-mirrors/conda-forge`), for Tapas and Nebi.
It was created from `nebari-dev/software-pack-template`; the template's examples, docs site and
their workflows have been removed.

- `chart/`: the Helm chart (`nebari-oci-mirror`) and its helm-unittest suites and check scripts
  under `chart/tests/`.
- `README.md` is the install guide. `examples/` holds `nebari-values.yaml` (AWS, Pod Identity,
  Tapas and Nebi as callers) and `argocd-app.yaml` (same values). When you add or change a value
  in `chart/values.yaml`, update the README values table and both examples in the same change
  (`values-wiring.sh` checks the table's value names and the rendered example).
- `docs/architecture/` holds this pack's contracts and confirmed patterns. `docs/*.md` (auth flow,
  NebariApp CRD reference, release-readiness checklist, docs-site requirements) are template
  reference docs. `docs/superpowers/` holds the design spec and the implementation plan.
- `tests/e2e/`: the kind journeys (`kind-e2e.sh`, `run.sh`), a pixi fixture lockfile and a stand-in for NIC's
  in-cluster CA (`manifests/test-ca.yaml`).
- `deploy/aws/`: OpenTofu for the AWS prerequisites (S3 bucket, IAM role scoped to the release's
  prefix, EKS Pod Identity association), with `tests/` run against a mocked provider.
- `docs/dependencies.md`: pinned versions and the advisory check done for each.
- `.github/`: lint, unit-test and e2e workflows, and `.github/scripts/check-template-leftovers.sh`,
  which fails if template identifiers return to `.github/` or `dev/`.

## Pack design constraints (from the spec)

- The mirror may slow or break an install; it must never change what gets installed. pixi checks
  the lockfile sha256 and the registry checks the blob digest. Do not add rewrites or alternative
  upstreams for the same path.
- No client writes: proxy mode refuses uploads, mounts and deletes. Do not add credentials or a
  push path.
- Exactly one replica, strategy `Recreate`. Distribution's proxy TTL keeps its schedule in
  `<storage root>/scheduler-state.json` and rewrites the whole file every 5 s while it changes, so two instances
  sharing a storage location overwrite each other's schedule. Do not add a `replicas` value or a
  PodDisruptionBudget.
- TLS comes from NIC's `nebari-ca-issuer`; clients trust it through `nebari-trust-bundle`. Do not
  add a pack-owned CA.
- The mirror is an internal service with no user-facing route: `nebariapp_integration: none`.
- Maturity is `level: experimental`. `pack-metadata.yaml` must validate against the dashboard
  schema.

Contracts are documented in `docs/architecture/contracts.md`. Changing a contract updates that file in the same PR.

## Commands

CI mirrors these; run them from the repo root. `.github/workflows/lint.yaml`:

```sh
bash .github/scripts/check-template-leftovers.sh
bash chart/tests/check-pack-metadata.sh          # needs pyyaml and check-jsonschema
uvx --from check-jsonschema check-jsonschema --builtin-schema vendor.github-workflows .github/workflows/*.y*ml
helm lint chart/ -f tests/e2e/ci-values.yaml
helm lint chart/                                 # bare, as the release's sync-chart step runs it
bash chart/tests/deterministic.sh                # two renders must be identical
helm template test chart/ -f tests/e2e/ci-values.yaml | kubeconform -strict -ignore-missing-schemas -summary
(cd deploy/aws && tofu fmt -check -recursive && tofu init -backend=false -lockfile=readonly && tofu validate && tofu test)
```

`.github/workflows/test.yaml` (unit tests):

```sh
helm unittest chart/                             # needs the helm-unittest plugin (v1.2.1 in CI)
bash chart/tests/config-rollout.sh               # needs helm and yq (mikefarah)
bash chart/tests/values-wiring.sh                # example renders as documented; README values table names the same values as values.yaml (names only, not defaults) (helm, jq, yq)
```

`.github/workflows/e2e.yaml` runs the kind journeys on pull requests touching `chart/` or
`tests/e2e/` (and on manual dispatch), once per storage backend. It installs pinned kind, helm and
kubectl, then runs:

```sh
bash tests/e2e/kind-e2e.sh               # up, test, down (needs docker, kind, helm, kubectl, jq, yq, openssl, base64)
bash tests/e2e/kind-e2e.sh up            # create or reuse kind cluster oci-mirror-e2e, cert-manager, trust-manager, a stand-in NIC CA, the chart
bash tests/e2e/kind-e2e.sh test [case..] # run tests/e2e/run.sh against it
bash tests/e2e/kind-e2e.sh down          # delete the cluster
KEEP_CLUSTER=1 bash tests/e2e/kind-e2e.sh   # full run, but leave the cluster up
STORAGE=filesystem|s3                    # storage backend for up (default filesystem); s3 adds a test SeaweedFS
```

The cases (`run.sh`) are the spec's journeys: `cold`, `warm`, `expired`, `ttl-expiry`,
`mirror-down`, `missing-upstream`, `push-refused`, `netpol`, `cert-renewal`. `warm` and `expired` need `cold` first; `cert-renewal` restarts the registry, so it runs last. `dev/Makefile` wraps them (`kind-up`, `e2e`, `down`).

Third-party actions are pinned to a full commit SHA with a version comment. Every container image in
the chart and in tests is pinned by digest. Every binary a workflow or script downloads is checked
against a pinned sha256 before use (see the kubeconform step in `lint.yaml`). One accepted exception:
the helm-unittest plugin is installed by version tag with `--verify=false` (as mem0-pack does); its
install script checks the binary only against the checksum file from the same release.

Releases go through `.github/workflows/release.yaml`, which calls `nebari-dev/.github`
`pack-release.yaml@v1` on any change to `chart/Chart.yaml` on `main` (or by manual dispatch from
`main`): it creates the GitHub Release `nebari-oci-mirror-<version>` (a `-` suffix makes it a
prerelease) and opens a PR in `nebari-dev/helm-repository`. So a PR that changes the version in
`chart/Chart.yaml` publishes a chart when it merges (an existing version is skipped); bump the version only when a release is
intended. No `tag-paths`: the pack ships no image. The repo was created from the template, whose
own `release.yaml` (same path) fired on creation and was then disabled in Actions settings and
deleted; if a version bump on `main` does not start "Release Chart", check
`gh workflow list --all` and enable it.

New chart checks go in `lint.yaml` (static) or `test.yaml` (unit) and in this section.
