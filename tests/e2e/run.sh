#!/usr/bin/env bash
# End-to-end journeys against the kind cluster that kind-e2e.sh brings up.
#
#   run.sh [case...]    run the named cases in order (default: all of them)
#
# Each case prints "PASS <case>" or "FAIL <case>: <reason>"; the script exits
# non-zero if any case fails. Cases that change the cluster put it back.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTEXT="${CONTEXT:-kind-oci-mirror-e2e}"
NAMESPACE="${NAMESPACE:-mirror}"
RELEASE="${RELEASE:-mirror}"
STORAGE="${STORAGE:-filesystem}"

FULLNAME="${RELEASE}-nebari-oci-mirror"
HOST="${FULLNAME}.${NAMESPACE}.svc"
M="oci://${HOST}/channel-mirrors/conda-forge"
CF="https://conda.anaconda.org/conda-forge"
WORKER1="oci-mirror-e2e-worker"
WORKER2="oci-mirror-e2e-worker2"

PIXI_IMAGE="ghcr.io/prefix-dev/pixi:0.83.0-trixie-slim@sha256:e68dfe75f1cc276c65163a4bea38d964b5bf59fd7966bf9a433ee0498b095a95"
CURL_IMAGE="docker.io/curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40"

# The fixture lockfile's packages: <repository path under channel-mirrors/conda-forge> <sha256>.
FIXTURE_BLOBS=(
  "linux-64/libzlib eb8a0db0aa570124f7d2a93d7c7f596e3390df5e047818d873baad32985fc736"
  "noarch/tzdata 2b7ca858879f183ce2dcc65b300f48a0133d5430550f35b23d80d405a0788dbf"
)

k() { kubectl --context "$CONTEXT" "$@"; }
log() { echo "--- $*" >&2; }

registry_pod() { k -n "$NAMESPACE" get pods -l "app.kubernetes.io/instance=${RELEASE}" -o jsonpath='{.items[0].metadata.name}'; }
registry_logs() { k -n "$NAMESPACE" logs "$(registry_pod)" -c registry; }
wait_ready() { k -n "$NAMESPACE" rollout status "deploy/${FULLNAME}" --timeout=180s >&2; }

# Count stored files (filesystem storage; s3 is added with the s3 slice).
# Fails unless it got a number: an empty result must never compare equal.
count_stored() {
  local n
  n=$(k -n "$NAMESPACE" exec "$(registry_pod)" -c registry -- \
    sh -c 'find /var/lib/registry -type f 2>/dev/null | wc -l') || return 1
  n="${n//[[:space:]]/}"
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  echo "$n"
}

blob_stored() {
  k -n "$NAMESPACE" exec "$(registry_pod)" -c registry -- \
    test -f "/var/lib/registry/docker/registry/v2/blobs/sha256/${1:0:2}/$1/data"
}

# Empty the cache: delete stored content, then restart so no descriptor stays in memory.
reset_storage() {
  k -n "$NAMESPACE" exec "$(registry_pod)" -c registry -- rm -rf /var/lib/registry/docker || return 1
  k -n "$NAMESPACE" rollout restart "deploy/${FULLNAME}" >&2 || return 1
  wait_ready || return 1
  [ "$(count_stored)" = 0 ]
}

# pixi_install <namespace> <node> <mirrors TOML array> [--expect-fail]
# Runs `pixi install --frozen` on the fixture in a fresh pod with an empty
# package cache, trusting the cluster CA through nebari-trust-bundle. Returns 0
# when the outcome matches the expectation.
pixi_install() {
  local ns="$1" node="$2" mirrors="$3" expect="${4:-}"
  local pod="pixi-$(date +%s%N | tail -c 9)"
  k -n "$ns" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  labels: {app: pixi-e2e}
spec:
  restartPolicy: Never
  nodeName: ${node}
  containers:
    - name: pixi
      image: ${PIXI_IMAGE}
      env:
        - {name: SSL_CERT_FILE, value: /etc/nebari/trust/ca-certificates.crt}
        - {name: PIXI_CACHE_DIR, value: /tmp/pixi-cache}
        - name: MIRRORS
          value: '${mirrors}'
      command:
        - sh
        - -c
        - |
          set -e
          mkdir -p /w/.pixi && cp /fixture/pixi.toml /fixture/pixi.lock /w/ && cd /w
          printf '[mirrors]\n"https://conda.anaconda.org/conda-forge" = %s\n' "\$MIRRORS" > .pixi/config.toml
          cat .pixi/config.toml
          pixi install --frozen
      volumeMounts:
        - {name: trust, mountPath: /etc/nebari/trust, readOnly: true}
        - {name: fixture, mountPath: /fixture, readOnly: true}
  volumes:
    - name: trust
      configMap: {name: nebari-trust-bundle}
    - name: fixture
      configMap: {name: pixi-fixture}
EOF
  local phase=""
  for _ in $(seq 300); do
    phase=$(k -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}')
    [ "$phase" = Succeeded ] || [ "$phase" = Failed ] && break
    sleep 2
  done
  k -n "$ns" logs "$pod" 2>&1 | tail -15 | sed 's/^/    /' >&2
  k -n "$ns" delete pod "$pod" --wait=false >/dev/null
  if [ "$expect" = --expect-fail ]; then
    [ "$phase" = Failed ]
  else
    [ "$phase" = Succeeded ]
  fi
}

# registry_request <method> <path>: prints "<status> <body>" from a caller pod.
registry_request() {
  local method="$1" path="$2" pod="curl-$(date +%s%N | tail -c 9)"
  k -n client-a run "$pod" --image="$CURL_IMAGE" --restart=Never --quiet \
    --overrides='{"spec":{"volumes":[{"name":"trust","configMap":{"name":"nebari-trust-bundle"}}],"containers":[{"name":"'"$pod"'","image":"'"$CURL_IMAGE"'","args":["-s","-o","/dev/stdout","-w","\n%{http_code}","--cacert","/etc/nebari/trust/ca-certificates.crt","-X","'"$method"'","https://'"$HOST$path"'"],"volumeMounts":[{"name":"trust","mountPath":"/etc/nebari/trust"}]}]}}' \
    >/dev/null
  k -n client-a wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=60s >/dev/null
  local out; out=$(k -n client-a logs "$pod")
  k -n client-a delete pod "$pod" --wait=false >/dev/null
  printf '%s %s\n' "$(printf '%s' "$out" | tail -1)" "$(printf '%s' "$out" | head -n -1)"
}

case_cold() {
  reset_storage || { echo "could not empty the cache before the cold install"; return 1; }
  pixi_install client-a "$WORKER1" "[\"$M\"]" || { echo "pixi install through the mirror alone failed"; return 1; }
  local entry repo dgst logs
  logs=$(registry_logs)
  for entry in "${FIXTURE_BLOBS[@]}"; do
    repo="${entry% *}"; dgst="${entry#* }"
    grep -q "scheduler entry for [^ ]*channel-mirrors/conda-forge/${repo}@sha256:${dgst}" <<<"$logs" \
      || { echo "no upstream fetch logged for ${repo}@sha256:${dgst}"; return 1; }
    blob_stored "$dgst" || { echo "blob ${dgst} not in storage"; return 1; }
  done
}

case_mirror_down() {
  k -n "$NAMESPACE" scale "deploy/${FULLNAME}" --replicas=0 >&2
  k -n "$NAMESPACE" wait --for=delete pod -l "app.kubernetes.io/instance=${RELEASE}" --timeout=120s >&2 || true
  local rc=0
  pixi_install client-a "$WORKER1" "[\"$M\", \"$CF\"]" || { echo "install with the mirror down and conda-forge second failed"; rc=1; }
  if [ $rc -eq 0 ]; then
    pixi_install client-a "$WORKER1" "[\"$M\"]" --expect-fail || { echo "control: install with only the down mirror did not fail"; rc=1; }
  fi
  k -n "$NAMESPACE" scale "deploy/${FULLNAME}" --replicas=1 >&2
  wait_ready
  return $rc
}

case_missing_upstream() {
  local broken="oci://${HOST}/channel-mirrors/no-such-channel"
  pixi_install client-a "$WORKER1" "[\"$broken\", \"$CF\"]" || { echo "install did not fall back to conda-forge"; return 1; }
  # Package blobs from a repository ghcr.io lacks get 500 (pixi falls back on it);
  # repodata manifests get 404. Capture first: grep -q in a pipe trips pipefail.
  # The JSON log keys are sorted, so the request URI precedes the response status.
  local logs; logs=$(registry_logs)
  grep -q '"http.request.uri":"/v2/channel-mirrors/no-such-channel/[^"]*/blobs/[^"]*".*"http.response.status":500' <<<"$logs" \
    || { echo "registry did not answer 500 for a package blob in the missing repository"; return 1; }
  pixi_install client-a "$WORKER1" "[\"$broken\"]" --expect-fail || { echo "control: install with only the missing channel did not fail"; return 1; }
}

case_push_refused() {
  local before after out tz="${FIXTURE_BLOBS[1]#* }"
  before=$(count_stored) || { echo "could not count stored files"; return 1; }
  out=$(registry_request POST /v2/channel-mirrors/conda-forge/noarch/tzdata/blobs/uploads/)
  log "upload: $out"
  case "$out" in 2*) echo "upload was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "upload not refused as UNSUPPORTED: $out"; return 1; }
  out=$(registry_request DELETE "/v2/channel-mirrors/conda-forge/noarch/tzdata/manifests/sha256:${tz}")
  log "delete: $out"
  case "$out" in 2*) echo "delete was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "delete not refused as UNSUPPORTED: $out"; return 1; }
  # storage.delete.enabled is on for TTL expiry; the API must still refuse blob deletes.
  out=$(registry_request DELETE "/v2/channel-mirrors/conda-forge/noarch/tzdata/blobs/sha256:${tz}")
  log "blob delete: $out"
  case "$out" in 2*) echo "blob delete was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "blob delete not refused as UNSUPPORTED: $out"; return 1; }
  after=$(count_stored) || { echo "could not count stored files"; return 1; }
  [ "$before" = "$after" ] || { echo "stored file count changed: $before -> $after"; return 1; }
}

ALL_CASES=(cold mirror-down missing-upstream push-refused)
cases=("$@")
[ ${#cases[@]} -gt 0 ] || cases=("${ALL_CASES[@]}")

failed=0
for c in "${cases[@]}"; do
  fn="case_${c//-/_}"
  if ! declare -F "$fn" >/dev/null; then echo "FAIL $c: unknown case"; failed=1; continue; fi
  log "case $c"
  if reason=$("$fn"); then
    echo "PASS $c"
  else
    echo "FAIL $c: ${reason:-see output above}"
    failed=1
  fi
done
exit "$failed"
