# Architecture patterns

Patterns this pack follows, confirmed by the owner. Each entry names its source so it can be re-checked.

### Deterministic renders: no `lookup` or random functions in templates

Chart templates render identically on every run, so they never call `lookup`, `randAlphaNum` or similar. Argo CD renders with `helm template`, and anything random or looked up changes on every sync. `chart/tests/deterministic.sh` renders twice and diffs.

**Source:** mem0-pack `docs/architecture/patterns.md`, mem0-pack `chart/tests/deterministic.sh`

**Confirmed:** 2026-11-30 (spec: docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md)

### One `callers[]` list drives the server's NetworkPolicy ingress

Each `callers[]` entry names a `namespace` and an optional `podSelector`; the server's NetworkPolicy admits the mirror port from each one. At least one caller is required when the policy is enabled. That rule is checked in the templates, not the schema, so a bare `helm lint` passes.

This pack's entries differ from mem0-pack's (spec Deviations): no `serviceAccount`, because there is no Secret to grant, and `podSelector` is optional, because the main caller is a whole app namespace. Here `podSelector` is a full Kubernetes LabelSelector (`matchLabels` and/or `matchExpressions`) rendered verbatim into the peer; mem0-pack's is a bare label map the template wraps in `matchLabels`. The schema rejects the mem0 shape, because a stray key dropped by a client would leave `{}` and admit the whole namespace.

**Source:** mem0-pack `chart/templates/networkpolicy.yaml`, mem0-pack `docs/architecture/contracts.md` ("Chart values callers list")

**Confirmed:** 2026-11-30 (spec: docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md)

### NetworkPolicy egress behind `networkPolicy.egress.enabled`: kube-dns, pack-specific rules, then `extra`

When egress is enabled, the policy allows DNS to kube-dns, then the pack's own destinations, then whatever the admin lists in `networkPolicy.egress.extra`, appended verbatim. Turning egress off drops `Egress` from `policyTypes`.

**Source:** mem0-pack `chart/templates/networkpolicy.yaml:31-58`

**Confirmed:** 2026-11-30 (spec: docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md)

### Restricted container security context from one helper, applied to every container

Every container's `securityContext` comes from one named template that takes the UID, so no container can drift from Pod Security `restricted`.

**Source:** mem0-pack `chart/templates/deployment.yaml:36-37,74-75,106-107`

**Confirmed:** 2026-11-30 (spec: docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md)

### kind e2e driver `tests/e2e/kind-e2e.sh up|test|down`

End-to-end journeys run in kind through one driver script: `up` creates or reuses the cluster from a node image pinned by digest, `test` runs `tests/e2e/run.sh`, `down` deletes it, and no argument runs all three. On failure it dumps pods, events and logs for the test namespaces.

**Source:** mem0-pack `tests/e2e/kind-e2e.sh`, `.github/workflows/e2e.yaml`

**Confirmed:** 2026-11-30 (spec: docs/superpowers/specs/2026-11-30-oci-mirror-pack-design.md)
