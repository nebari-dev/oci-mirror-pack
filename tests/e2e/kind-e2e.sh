#!/usr/bin/env bash
# Bootstrap and drive the kind cluster used for the pack's end-to-end journeys.
#
#   kind-e2e.sh up     create (or reuse) the cluster, cert-manager, trust-manager,
#                      the stand-in NIC CA, namespaces, and install the chart
#   kind-e2e.sh test   run tests/e2e/run.sh (extra args are passed through)
#   kind-e2e.sh down   delete the cluster
#   kind-e2e.sh        up, test, then down (set KEEP_CLUSTER=1 to skip the teardown)
#
# STORAGE=filesystem|s3 picks the chart's storage backend (default filesystem).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

CLUSTER=oci-mirror-e2e
CONTEXT="kind-${CLUSTER}"
NODE_IMAGE="kindest/node:v1.35.8@sha256:07b2536e30b803ed61d1677a79df6115f798ce64c80f9e22f6ed45afd09323c0"
STORAGE="${STORAGE:-filesystem}"
RELEASE=mirror
NAMESPACE=mirror

JETSTACK_REPO=https://charts.jetstack.io
CERT_MANAGER_VERSION=v1.17.2
TRUST_MANAGER_VERSION=v0.22.1
# Images pinned by digest (the tags these charts would otherwise pull).
CM_CONTROLLER="sha256:2c314feeb5e8b1a250a93be96542f086abc9df2de8e1a0cd7bd491cc7cc7ac08"     # cert-manager-controller:v1.17.2
CM_WEBHOOK="sha256:37b16a9dff004a755e5be11a4369aea4d5dd5895f98e1f7def886adca7f5c7b6"        # cert-manager-webhook:v1.17.2
CM_CAINJECTOR="sha256:ec56edb1161dbcdcb60b5408dd040c877b9f70161b71270c6439ad185796b5b7"     # cert-manager-cainjector:v1.17.2
CM_STARTUPAPICHECK="sha256:e18989b4f9126a94ee40856589eba247519d55225b68b49e82a06934c27c2910" # cert-manager-startupapicheck:v1.17.2
CM_ACMESOLVER="sha256:bba1a80cf367bd9fbf1b8c90c589eea88861c169841ecbc406cf15d5900d30ac"     # cert-manager-acmesolver:v1.17.2
TM_IMAGE="sha256:23e2ab0711d77c3d25a7297d480883e8d037659db88dcdc0dab788a08a1b2097"          # trust-manager:v0.22.1
TM_PACKAGE="sha256:06fe54a72d1ddb268d64a022d0d9f031aa93204136a8e9a131913fc968a3889d"        # trust-pkg-debian-bookworm:20230311-deb12u1.6

DUMP_NAMESPACES=("$NAMESPACE" client-a client-b cert-manager s3)
S3_BUCKET=oci-mirror
S3_ENDPOINT=http://s3.s3.svc:8333

k() { kubectl --context "$CONTEXT" "$@"; }

dump() {
  echo "=== failure: dumping cluster state ===" >&2
  kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || return 0
  local ns pod c
  for ns in "${DUMP_NAMESPACES[@]}"; do
    k get ns "$ns" >/dev/null 2>&1 || continue
    echo "--- namespace $ns: pods ---" >&2
    k -n "$ns" get pods -o wide >&2 || true
    echo "--- namespace $ns: events ---" >&2
    k -n "$ns" get events --sort-by=.lastTimestamp >&2 || true
    for pod in $(k -n "$ns" get pods -o name 2>/dev/null); do
      for c in $(k -n "$ns" get "$pod" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}' 2>/dev/null); do
        echo "--- logs $ns/$pod/$c ---" >&2
        k -n "$ns" logs "$pod" -c "$c" --tail=200 >&2 || true
      done
    done
  done
}

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

install_cert_manager() {
  helm --kube-context "$CONTEXT" upgrade --install cert-manager cert-manager \
    --repo "$JETSTACK_REPO" --version "$CERT_MANAGER_VERSION" \
    --namespace cert-manager --create-namespace \
    --set crds.enabled=true \
    --set image.digest="$CM_CONTROLLER" \
    --set webhook.image.digest="$CM_WEBHOOK" \
    --set cainjector.image.digest="$CM_CAINJECTOR" \
    --set startupapicheck.image.digest="$CM_STARTUPAPICHECK" \
    --set acmesolver.image.digest="$CM_ACMESOLVER" \
    --wait --timeout 5m
  helm --kube-context "$CONTEXT" upgrade --install trust-manager trust-manager \
    --repo "$JETSTACK_REPO" --version "$TRUST_MANAGER_VERSION" \
    --namespace cert-manager \
    --set crds.enabled=true \
    --set app.trust.namespace=cert-manager \
    --set defaultPackage.enabled=true \
    --set image.digest="$TM_IMAGE" \
    --set defaultPackageImage.digest="$TM_PACKAGE" \
    --wait --timeout 5m
}

install_test_ca() {
  # trust-manager's validating webhook can refuse connections for a while after
  # helm --wait returns (its serving cert is issued by cert-manager), so retry
  # the apply until the webhook accepts the Bundle.
  k -n cert-manager rollout status deploy/trust-manager --timeout=180s
  local i
  for i in $(seq 30); do
    k apply -f "$HERE/manifests/test-ca.yaml" && break
    [ "$i" -eq 30 ] && return 1
    echo "webhook not ready yet, retrying in 5s" >&2
    sleep 5
  done
  k -n cert-manager wait --for=condition=Ready certificate/nebari-root-ca --timeout=120s
  k wait --for=condition=Ready clusterissuer/nebari-ca-issuer --timeout=120s
}

create_namespaces() {
  local ns
  for ns in "$NAMESPACE" client-a client-b; do
    k create namespace "$ns" --dry-run=client -o yaml | k apply -f -
  done
  # The chart must pass restricted Pod Security admission, not only field checks.
  k label namespace "$NAMESPACE" pod-security.kubernetes.io/enforce=restricted --overwrite
  for ns in client-a client-b; do
    k -n "$ns" create configmap pixi-fixture \
      --from-file="$HERE/fixtures/env/pixi.toml" --from-file="$HERE/fixtures/env/pixi.lock" \
      --dry-run=client -o yaml | k apply -f -
    k -n "$ns" create configmap pixi-fixture-absent \
      --from-file="$HERE/fixtures/absent/pixi.toml" --from-file="$HERE/fixtures/absent/pixi.lock" \
      --dry-run=client -o yaml | k apply -f -
    # trust-manager projects the bundle into every namespace; wait for it.
    for _ in $(seq 60); do
      k -n "$ns" get configmap nebari-trust-bundle >/dev/null 2>&1 && break
      sleep 2
    done
    k -n "$ns" get configmap nebari-trust-bundle >/dev/null
  done
}

# Test-only S3 (SeaweedFS) with one bucket, and the static keys Secret the chart reads.
install_s3() {
  k apply -f "$HERE/manifests/s3.yaml"
  k -n s3 rollout status deploy/s3 --timeout=180s
  k -n s3 rollout status deploy/s3-client --timeout=180s
  k -n s3 exec deploy/s3 -- sh -c "echo 's3.bucket.create -name $S3_BUCKET' | weed shell" >/dev/null
  k -n s3 exec deploy/s3-client -- aws s3api head-bucket --bucket "$S3_BUCKET"
  k -n "$NAMESPACE" create secret generic s3-keys \
    --from-literal=access-key=e2e-access-key --from-literal=secret-key=e2e-secret-key-not-real \
    --dry-run=client -o yaml | k apply -f -
}

install_chart() {
  local storage_args=()
  if [ "$STORAGE" = s3 ]; then
    storage_args=(
      --set storage.s3.bucket="$S3_BUCKET" --set storage.s3.region=us-east-1
      --set storage.s3.regionEndpoint="$S3_ENDPOINT" --set storage.s3.forcePathStyle=true
      --set storage.s3.auth=staticKeys --set storage.s3.existingSecret=s3-keys
    )
  fi
  helm --kube-context "$CONTEXT" upgrade --install "$RELEASE" "$ROOT/chart" \
    --namespace "$NAMESPACE" \
    -f "$HERE/ci-values.yaml" \
    --set storage.type="$STORAGE" \
    "${storage_args[@]}" \
    "$@" \
    --wait --timeout 5m
}

up() {
  trap 'rc=$?; [ $rc -ne 0 ] && dump; exit $rc' EXIT
  if cluster_exists; then
    echo "reusing kind cluster $CLUSTER"
  else
    kind create cluster --name "$CLUSTER" --image "$NODE_IMAGE" --config "$HERE/kind-config.yaml" --wait 120s
  fi
  k wait --for=condition=Ready node --all --timeout=120s
  install_cert_manager
  install_test_ca
  create_namespaces
  [ "$STORAGE" = s3 ] && install_s3
  install_chart
  trap - EXIT
}

# Returns run.sh's exit status explicitly: callers use `run_tests || rc=$?`, and
# set -e does not apply inside a function called from a || list.
run_tests() {
  local rc=0
  CONTEXT="$CONTEXT" NAMESPACE="$NAMESPACE" RELEASE="$RELEASE" STORAGE="$STORAGE" \
    bash "$HERE/run.sh" "$@" || rc=$?
  [ "$rc" -eq 0 ] || dump
  return "$rc"
}

down() { kind delete cluster --name "$CLUSTER"; }

case "${1:-all}" in
  up) up ;;
  test) shift; run_tests "$@" ;;
  down) down ;;
  all)
    up
    rc=0
    run_tests || rc=$?
    [ "${KEEP_CLUSTER:-0}" = 1 ] || down
    exit "$rc"
    ;;
  *) echo "usage: $0 [up|test|down]" >&2; exit 2 ;;
esac
