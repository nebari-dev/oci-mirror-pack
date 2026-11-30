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
- `docs/architecture/` holds this pack's contracts and confirmed patterns. `docs/*.md` (auth flow,
  NebariApp CRD reference, release-readiness checklist, docs-site requirements) are template
  reference docs. `docs/superpowers/` holds the design spec and the implementation plan.
- `.github/`: lint and unit-test workflows, and `.github/scripts/check-template-leftovers.sh`,
  which fails if template identifiers return to `.github/` or `dev/`.

## Pack design constraints (from the spec)

- The mirror may slow or break an install; it must never change what gets installed. pixi checks
  the lockfile sha256 and the registry checks the blob digest. Do not add rewrites or alternative
  upstreams for the same path.
- No client writes: proxy mode refuses uploads, mounts and deletes. Do not add credentials or a
  push path.
- Exactly one replica, strategy `Recreate`. Two Distribution instances sharing a storage location
  overwrite each other's `/scheduler-state.json`. Do not add a `replicas` value or a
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
helm lint chart/
bash chart/tests/deterministic.sh                # two renders must be identical
helm template test chart/ | kubeconform -strict -ignore-missing-schemas -summary
```

`.github/workflows/test.yaml` (unit tests):

```sh
helm unittest chart/                             # needs the helm-unittest plugin (v1.2.1 in CI)
```

Third-party actions are pinned to a full commit SHA with a version comment. Every container image in
the chart and in tests is pinned by digest. Every binary a workflow or script downloads is checked
against a pinned sha256 before use (see the kubeconform step in `lint.yaml`). One accepted exception:
the helm-unittest plugin is installed by version tag with `--verify=false` (as mem0-pack does); its
install script checks the binary only against the checksum file from the same release.

There is deliberately no `release.yaml` yet: `pack-release.yaml@v1` releases on any change to
`chart/Chart.yaml` on `main`, so the release workflow is added only when the chart is ready to
publish (plan Slice 6). The template's own release, image and docs workflows were disabled in the
repo's Actions settings after repo creation fired a stray template release.

New chart checks go in `lint.yaml` (static) or `test.yaml` (unit) and in this section.
