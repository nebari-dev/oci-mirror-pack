#!/usr/bin/env bash
# End-to-end journeys against the kind cluster that kind-e2e.sh brings up.
#
#   run.sh [case...]    run the named cases in order (default: all of them)
#
# Each case prints "PASS <case>" or "FAIL <case>: <reason>"; the script exits
# non-zero if any case fails. Cases that change the cluster put it back.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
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
OPENSSL_IMAGE="docker.io/alpine/openssl:3.5.4@sha256:42c7389ef077aed0eb4e96d0abbd094083d701bbaff1313073b061c0c9cd8278"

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

# Storage access for both backends. Filesystem: exec into the registry pod.
# S3: the s3-client pod (aws-cli) in kind-e2e.sh's test S3, under the chart's
# default root directory /<namespace>/<release>.
S3_BUCKET=oci-mirror
S3_PREFIX="${NAMESPACE}/${RELEASE}"
FS_ROOT=/var/lib/registry
blob_key() { echo "docker/registry/v2/blobs/sha256/${1:0:2}/$1/data"; }
reg_exec() { k -n "$NAMESPACE" exec "$(registry_pod)" -c registry -- "$@"; }
s3() { k -n s3 exec deploy/s3-client -- aws "$@"; }

# Count stored content under docker/ (the TTL scheduler keeps its state file,
# scheduler-state.json, at the storage root). Fails unless it got a number: an empty result must
# never compare equal to another empty result.
count_stored() {
  local n
  if [ "$STORAGE" = s3 ]; then
    # SeaweedFS omits KeyCount for an empty prefix, so count Contents instead.
    n=$(s3 s3api list-objects-v2 --bucket "$S3_BUCKET" --prefix "$S3_PREFIX/docker/" --query 'length(Contents || `[]`)' --output text) || return 1
  else
    n=$(reg_exec sh -c "find $FS_ROOT/docker -type f 2>/dev/null | wc -l") || return 1
  fi
  n="${n//[[:space:]]/}"
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  echo "$n"
}

blob_stored() {
  if [ "$STORAGE" = s3 ]; then
    s3 s3api head-object --bucket "$S3_BUCKET" --key "$S3_PREFIX/$(blob_key "$1")" >/dev/null 2>&1
  else
    reg_exec test -f "$FS_ROOT/$(blob_key "$1")"
  fi
}

# Delete one blob's data and leave its link (data lost or wiped by hand).
delete_blob_data() {
  if [ "$STORAGE" = s3 ]; then
    s3 s3 rm "s3://$S3_BUCKET/$S3_PREFIX/$(blob_key "$1")" >&2
  else
    reg_exec rm "$FS_ROOT/$(blob_key "$1")"
  fi
}

# Empty the cache, restart the registry, and check storage is empty. A leftover
# egress cut from an interrupted warm run would stop the restart (the registry
# needs its upstream to start), so it is removed first.
reset_storage() {
  restore_registry_egress || return 1
  if [ "$STORAGE" = s3 ]; then
    s3 s3 rm "s3://$S3_BUCKET/$S3_PREFIX/docker/" --recursive >/dev/null || return 1
  else
    reg_exec rm -rf "$FS_ROOT/docker" || return 1
  fi
  k -n "$NAMESPACE" rollout restart "deploy/${FULLNAME}" >&2 || return 1
  wait_ready || return 1
  [ "$(count_stored)" = 0 ]
}

# Cut the registry's internet egress by emptying the chart NetworkPolicy's
# upstream CIDRs (DNS and the test S3 stay allowed). This changes no rendered
# config, so the pod is not restarted. (The registry cannot start without its
# upstream: it GETs <upstream>/v2/ at startup, registry/proxy/proxyauth.go:76,
# and panics on error. So warm restarts it first, then cuts egress.)
# Upgrades from the working-tree chart: if the chart changed since `up`, this
# also rolls the Deployment, and a pod restarted with egress cut cannot start.
set_upstream_cidrs() {
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" upgrade "$RELEASE" "$ROOT/chart" \
    --reuse-values --set-json "networkPolicy.egress.upstreamCIDRs=$1" --wait --timeout 5m >/dev/null
}
# Restore whatever was in effect before the cut: the release's own value if it
# set one, else the chart default read from values.yaml.
UPSTREAM_CIDRS_BEFORE_CUT=""
current_upstream_cidrs() {
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json \
    | jq -c '.networkPolicy.egress.upstreamCIDRs // empty'
}
cut_registry_egress() {
  UPSTREAM_CIDRS_BEFORE_CUT=$(current_upstream_cidrs) || return 1
  if [ -z "$UPSTREAM_CIDRS_BEFORE_CUT" ] || [ "$UPSTREAM_CIDRS_BEFORE_CUT" = "[]" ]; then
    UPSTREAM_CIDRS_BEFORE_CUT=$(yq -o=json -I=0 '.networkPolicy.egress.upstreamCIDRs' "$ROOT/chart/values.yaml")
  fi
  set_upstream_cidrs '[]'
}
restore_registry_egress() {
  local cur
  cur=$(current_upstream_cidrs) || return 1
  [ "$cur" = "[]" ] || return 0
  set_upstream_cidrs "${UPSTREAM_CIDRS_BEFORE_CUT:-$(yq -o=json -I=0 '.networkPolicy.egress.upstreamCIDRs' "$ROOT/chart/values.yaml")}"
}

# True while ghcr.io answers from inside the registry pod (any HTTP status counts).
upstream_reachable_from_registry() {
  # busybox wget exits 1 for HTTP errors and network errors alike; an HTTP
  # answer (ghcr.io sends 401 to anonymous /v2/) means it is reachable.
  reg_exec sh -c 'out=$(wget -q -T 5 -O /dev/null https://ghcr.io/v2/ 2>&1) || echo "$out" | grep -q "server returned error"'
}

# pixi_install <namespace> <node> <mirrors TOML array> [--expect-fail]
# Runs `pixi install --frozen` on the fixture in a fresh pod with an empty
# package cache, trusting the cluster CA through nebari-trust-bundle. Returns 0
# when the outcome matches the expectation. PIXI_FIXTURE names another fixture
# ConfigMap; PIXI_COMMAND replaces the install command (run in /w after the
# fixture is copied and the mirrors config written). The pod's log is kept in
# $PIXI_LOG for the caller to inspect. PIXI_COMMAND and the mirrors array go
# into single-quoted YAML scalars: they must not contain a single quote.
PIXI_LOG="$(mktemp)"
trap 'rm -f "$PIXI_LOG"' EXIT
pixi_install() {
  local ns="$1" node="$2" mirrors="$3" expect="${4:-}"
  local fixture="${PIXI_FIXTURE:-pixi-fixture}" command="${PIXI_COMMAND:-pixi install --frozen}"
  local pod="pixi-$(date +%s%N | tail -c 9)"
  # A missing fixture would leave the pod Pending until the poll times out.
  k -n "$ns" get configmap "$fixture" >/dev/null || { echo "no ConfigMap $fixture in $ns (re-run kind-e2e.sh up)" >&2; return 1; }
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
        - name: PIXI_COMMAND
          value: '${command}'
      command:
        - sh
        - -c
        - |
          set -e
          mkdir -p /w/.pixi && cp /fixture/pixi.toml /fixture/pixi.lock /w/ && cd /w
          printf '[mirrors]\n"https://conda.anaconda.org/conda-forge" = %s\n' "\$MIRRORS" > .pixi/config.toml
          cat .pixi/config.toml
          sh -c "\$PIXI_COMMAND"
      volumeMounts:
        - {name: trust, mountPath: /etc/nebari/trust, readOnly: true}
        - {name: fixture, mountPath: /fixture, readOnly: true}
  volumes:
    - name: trust
      configMap: {name: nebari-trust-bundle}
    - name: fixture
      configMap: {name: ${fixture}}
EOF
  local phase=""
  for _ in $(seq 300); do
    phase=$(k -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}')
    [ "$phase" = Succeeded ] || [ "$phase" = Failed ] && break
    sleep 2
  done
  k -n "$ns" logs "$pod" >"$PIXI_LOG" 2>&1 || true
  tail -15 "$PIXI_LOG" | sed 's/^/    /' >&2
  k -n "$ns" delete pod "$pod" --wait=false >/dev/null
  if [ "$expect" = --expect-fail ]; then
    [ "$phase" = Failed ]
  else
    [ "$phase" = Succeeded ]
  fi
}

# connect_code <namespace>: curl's exit code for an HTTPS request to the mirror
# from a pod in that namespace (0 = connected; 28 = timed out).
connect_code() {
  local ns="$1" pod="conn-$(date +%s%N | tail -c 9)"
  k -n "$ns" run "$pod" --image="$CURL_IMAGE" --restart=Never --quiet \
    --overrides='{"spec":{"volumes":[{"name":"trust","configMap":{"name":"nebari-trust-bundle"}}],"containers":[{"name":"'"$pod"'","image":"'"$CURL_IMAGE"'","command":["sh","-c","curl -s -o /dev/null --connect-timeout 5 --cacert /etc/nebari/trust/ca-certificates.crt https://'"$HOST"'/v2/; echo rc=$?"],"volumeMounts":[{"name":"trust","mountPath":"/etc/nebari/trust"}]}]}}' \
    >/dev/null
  k -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=60s >/dev/null
  k -n "$ns" logs "$pod" | sed -n 's/^rc=//p'
  k -n "$ns" delete pod "$pod" --wait=false >/dev/null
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

# Cold: the cache starts empty (checked), pixi uses the mirror alone, and each
# package ends up in storage, so the bytes came through the mirror and were kept.
case_cold() {
  reset_storage || { echo "could not empty the cache before the cold install"; return 1; }
  pixi_install client-a "$WORKER1" "[\"$M\"]" || { echo "pixi install through the mirror alone failed"; return 1; }
  local entry dgst
  for entry in "${FIXTURE_BLOBS[@]}"; do
    dgst="${entry#* }"
    blob_stored "$dgst" || { echo "blob ${dgst} not in storage after the cold install"; return 1; }
  done
}

# Warm: a restarted registry (nothing in memory) with its internet egress cut
# serves a fresh pixi pod on the other node from storage alone. Needs cold first.
case_warm() {
  local entry rc=0
  for entry in "${FIXTURE_BLOBS[@]}"; do
    blob_stored "${entry#* }" || { echo "run cold first: ${entry#* } is not stored"; return 1; }
  done
  { k -n "$NAMESPACE" rollout restart "deploy/${FULLNAME}" >&2 && wait_ready; } || { echo "could not restart the registry"; return 1; }
  upstream_reachable_from_registry || { echo "probe broken: ghcr.io not reachable before the cut"; return 1; }
  if ! cut_registry_egress; then
    echo "could not cut the registry's egress"; rc=1
  else
    for _ in $(seq 12); do upstream_reachable_from_registry || break; sleep 5; done
    if upstream_reachable_from_registry; then
      echo "ghcr.io still reachable from the registry after the egress cut"; rc=1
    else
      pixi_install client-a "$WORKER2" "[\"$M\"]" || { echo "install from storage with the upstream cut off failed"; rc=1; }
    fi
  fi
  # Always restore, and wait until the upstream is reachable again: later cases
  # fetch from it, and the policy update reaches the enforcer asynchronously.
  if restore_registry_egress; then
    for _ in $(seq 12); do upstream_reachable_from_registry && break; sleep 5; done
    upstream_reachable_from_registry || { echo "ghcr.io still unreachable after restoring egress"; rc=1; }
  else
    echo "could not restore the registry's egress"; rc=1
  fi
  return $rc
}

# Expired: blob data removed out of band (lost, or wiped by hand) leaves
# its link behind; the next install through the mirror alone re-fetches it.
case_expired() {
  local entry dgst
  for entry in "${FIXTURE_BLOBS[@]}"; do
    dgst="${entry#* }"
    blob_stored "$dgst" || { echo "run cold first: $dgst is not stored"; return 1; }
    delete_blob_data "$dgst" || { echo "could not delete $dgst"; return 1; }
    ! blob_stored "$dgst" || { echo "$dgst still stored after delete"; return 1; }
  done
  pixi_install client-a "$WORKER1" "[\"$M\"]" || { echo "install after the data expired failed"; return 1; }
  for entry in "${FIXTURE_BLOBS[@]}"; do
    blob_stored "${entry#* }" || { echo "${entry#* } was not re-fetched into storage"; return 1; }
  done
}

# set_ttl <duration>: change cache.ttl with helm upgrade (rolls the registry pod).
set_ttl() {
  helm --kube-context "$CONTEXT" -n "$NAMESPACE" upgrade "$RELEASE" "$ROOT/chart" \
    --reuse-values --set-string "cache.ttl=$1" --wait --timeout 5m >/dev/null
}

# TTL expiry: with a 1-minute ttl, Distribution deletes a fetched blob's data
# by itself (blobs.Delete then RemoveBlob, registry/proxy/proxyregistry.go:83-91),
# on both backends, and logs it. Restores the ttl afterwards.
case_ttl_expiry() {
  local entry dgst rc=0 logs
  local before
  before=$(helm --kube-context "$CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json | jq -r '.cache.ttl // empty')
  if ! set_ttl 1m; then
    echo "could not set a 1-minute ttl"; rc=1
  elif ! reset_storage; then
    echo "could not empty the cache"; rc=1
  elif ! pixi_install client-a "$WORKER1" "[\"$M\"]"; then
    echo "install through the mirror failed"; rc=1
  else
    for entry in "${FIXTURE_BLOBS[@]}"; do
      blob_stored "${entry#* }" || { echo "${entry#* } was not stored"; rc=1; }
    done
    if [ $rc -eq 0 ]; then
      for _ in $(seq 36); do
        local left=0
        for entry in "${FIXTURE_BLOBS[@]}"; do blob_stored "${entry#* }" && left=$((left + 1)); done
        [ "$left" -eq 0 ] && break
        sleep 5
      done
      for entry in "${FIXTURE_BLOBS[@]}"; do
        dgst="${entry#* }"
        ! blob_stored "$dgst" || { echo "blob $dgst still stored 3 minutes after a 1-minute ttl"; rc=1; }
      done
      logs=$(registry_logs)
      grep -q "Deleting blob" <<<"$logs" || { echo "the registry did not log a TTL deletion"; rc=1; }
    fi
  fi
  set_ttl "${before:-$(yq '.cache.ttl' "$ROOT/chart/values.yaml")}" || { echo "could not restore the ttl"; rc=1; }
  return $rc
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

# Solve: with the mirror alone, pixi solves from scratch (no lockfile) and
# installs, so repodata as well as packages come through the mirror. The lockfile
# it writes names conda-forge, not the mirror, so it stays usable elsewhere.
case_solve() {
  # Earlier cases fetch repodata too, so count only the requests made during this one.
  local re='"http.request.uri":"/v2/channel-mirrors/conda-forge/[^"]*/repodata.json/[^"]*".*"http.response.status":200'
  local before after
  before=$(registry_logs | grep -c "$re") || true
  PIXI_COMMAND='rm pixi.lock && pixi install && ! grep -q "oci://" pixi.lock && grep -q "conda: https://conda.anaconda.org/conda-forge/" pixi.lock' \
    pixi_install client-a "$WORKER1" "[\"$M\"]" || { echo "solve and install through the mirror alone failed"; return 1; }
  after=$(registry_logs | grep -c "$re") || true
  [ "${after:-0}" -gt "${before:-0}" ] || { echo "the registry served no repodata.json during the solve"; return 1; }
}

# Late version: a build conda-forge has and ghcr.io does not have yet (here, one
# that exists nowhere) in a repository ghcr.io has. The registry answers 404, and
# pixi 0.83.0 treats a mirror's 404 as final: it does not try conda-forge, even
# listed second (rattler_networking 0.34.0 mirror_middleware.rs marks a mirror
# failed only on 5xx or a connection error). The build exists nowhere, so the
# install fails either way: the check is that pixi's error names the mirror. If
# pixi starts trying conda-forge after a 404, the error names conda-forge, this
# case fails, and the README's "A version is late" entry needs rewriting.
case_late_version() {
  local re='"http.request.uri":"/v2/channel-mirrors/conda-forge/noarch/tzdata/manifests/2099a-h0000000_0".*"http.response.status":404'
  local before after
  before=$(registry_logs | grep -c "$re") || true
  PIXI_FIXTURE=pixi-fixture-absent pixi_install client-a "$WORKER1" "[\"$M\", \"$CF\"]" --expect-fail \
    || { echo "install of a build absent from the mirror did not fail"; return 1; }
  # pixi wraps URLs across lines with box-drawing characters: flatten to printable ASCII.
  local out; out=$(LC_ALL=C tr -cd '[:graph:]' <"$PIXI_LOG")
  grep -qF "404NotFound" <<<"$out" || { echo "pixi did not report a 404"; return 1; }
  grep -qF "conda.anaconda.org/conda-forge/noarch/tzdata-2099a" <<<"$out" \
    && { echo "pixi tried conda-forge after the mirror's 404 (fallback now works: update the README)"; return 1; }
  grep -qF "${HOST}/v2/channel-mirrors/conda-forge/noarch/tzdata/" <<<"$out" \
    || { echo "pixi's error does not name the mirror"; return 1; }
  after=$(registry_logs | grep -c "$re") || true
  [ "${after:-0}" -gt "${before:-0}" ] || { echo "the registry did not answer 404 for the missing tag"; return 1; }
}

case_push_refused() {
  local before after out tz="${FIXTURE_BLOBS[1]#* }"
  before=$(count_stored) || { echo "could not count stored files"; return 1; }
  [ "$before" -gt 0 ] || { echo "nothing stored to protect; run cold first"; return 1; }
  out=$(registry_request POST /v2/channel-mirrors/conda-forge/noarch/tzdata/blobs/uploads/)
  log "upload: $out"
  case "$out" in 2*) echo "upload was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "upload not refused as UNSUPPORTED: $out"; return 1; }
  out=$(registry_request DELETE "/v2/channel-mirrors/conda-forge/noarch/tzdata/manifests/sha256:${tz}")
  log "delete: $out"
  case "$out" in 2*) echo "delete was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "delete not refused as UNSUPPORTED: $out"; return 1; }
  # Tag deletes: with storage.delete on, proxy mode's isCache check is the only
  # guard left (registry/handlers/manifests.go:440-443).
  out=$(registry_request DELETE "/v2/channel-mirrors/conda-forge/noarch/tzdata/manifests/2026e-h5d301ff_0")
  log "tag delete: $out"
  case "$out" in 2*) echo "tag delete was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "tag delete not refused as UNSUPPORTED: $out"; return 1; }
  # Proxy mode must refuse blob deletes through the API.
  out=$(registry_request DELETE "/v2/channel-mirrors/conda-forge/noarch/tzdata/blobs/sha256:${tz}")
  log "blob delete: $out"
  case "$out" in 2*) echo "blob delete was accepted: $out"; return 1 ;; esac
  grep -q UNSUPPORTED <<<"$out" || { echo "blob delete not refused as UNSUPPORTED: $out"; return 1; }
  after=$(count_stored) || { echo "could not count stored files"; return 1; }
  [ "$before" = "$after" ] || { echo "stored file count changed: $before -> $after"; return 1; }
}

# Netpol: only namespaces in callers reach the mirror. client-a is a caller;
# client-b is not and times out. (The chart's NetworkPolicy is on in kind.)
case_netpol() {
  local a b
  a=$(connect_code client-a) || { echo "could not run the client-a probe"; return 1; }
  b=$(connect_code client-b) || { echo "could not run the client-b probe"; return 1; }
  log "client-a curl rc=$a, client-b curl rc=$b"
  [ "$a" = 0 ] || { echo "caller client-a could not reach the mirror (curl rc=$a)"; return 1; }
  [ "$b" = 28 ] || { echo "non-caller client-b was not refused by timeout (curl rc=$b)"; return 1; }
}

# Serial of the certificate the mirror serves, read over TLS from a caller pod.
served_serial() {
  local pod="tls-$(date +%s%N | tail -c 9)" out
  k -n client-a run "$pod" --image="$OPENSSL_IMAGE" --restart=Never --quiet \
    --overrides='{"spec":{"containers":[{"name":"'"$pod"'","image":"'"$OPENSSL_IMAGE"'","command":["sh","-c","openssl s_client -connect '"$HOST"':443 -servername '"$HOST"' </dev/null 2>/dev/null | openssl x509 -noout -serial"]}]}}' \
    >/dev/null
  # Wait for either terminal phase: if the connection fails, the pipeline exits
  # non-zero and the pod ends Failed, which a wait for Succeeded would sit out.
  local phase=""
  for _ in $(seq 30); do
    phase=$(k -n client-a get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)
    [ "$phase" = Succeeded ] || [ "$phase" = Failed ] && break
    sleep 2
  done
  out=$(k -n client-a logs "$pod" 2>/dev/null | sed -n 's/^serial=//p')
  k -n client-a delete pod "$pod" --wait=false >/dev/null
  [ -n "$out" ] && echo "$out"
}
# Serial of the certificate in the Secret cert-manager maintains.
secret_serial() {
  k -n "$NAMESPACE" get secret "${FULLNAME}-tls" -o jsonpath='{.data.tls\.crt}' 2>/dev/null \
    | base64 -d 2>/dev/null | openssl x509 -noout -serial 2>/dev/null | sed -n 's/^serial=//p'
}
registry_restarts() {
  k -n "$NAMESPACE" get pod "$(registry_pod)" -o jsonpath='{.status.containerStatuses[?(@.name=="registry")].restartCount}'
}

# Cert renewal: cert-manager reissues the serving certificate (here by deleting
# its Secret: new key, new serial); kubelet refreshes the mounted files; the
# liveness probe sees the hash change and restarts the registry, which then
# serves the new certificate. No one acts on the Deployment.
case_cert_renewal() {
  local old new served restarts_before n
  old=$(secret_serial); served=$(served_serial) || { echo "could not read the served certificate"; return 1; }
  [ -n "$old" ] && [ "$old" = "$served" ] || { echo "served serial ($served) does not match the Secret ($old) before renewal"; return 1; }
  # A healthy registry is left alone: it has been up for several probe periods.
  restarts_before=$(registry_restarts)
  [ "$restarts_before" = 0 ] || { echo "the registry restarted $restarts_before times before any renewal"; return 1; }
  k -n "$NAMESPACE" delete secret "${FULLNAME}-tls" >&2 || { echo "could not delete the certificate Secret"; return 1; }
  for _ in $(seq 60); do new=$(secret_serial); [ -n "$new" ] && [ "$new" != "$old" ] && break; sleep 2; done
  [ -n "$new" ] && [ "$new" != "$old" ] || { echo "cert-manager did not reissue the certificate"; return 1; }
  for _ in $(seq 60); do
    n=$(registry_restarts)
    [ -n "$n" ] && [ "$n" -gt "$restarts_before" ] && break
    sleep 5
  done
  [ "$(registry_restarts)" -gt "$restarts_before" ] || { echo "the registry did not restart within 5 minutes of the renewal"; return 1; }
  # A container restart is not a rollout, so wait on the pod's Ready condition.
  k -n "$NAMESPACE" wait --for=condition=Ready pod -l "app.kubernetes.io/instance=${RELEASE}" --timeout=180s >&2 \
    || { echo "the registry did not become ready after restarting"; return 1; }
  # Ready does not mean the Service routes to the restarted pod yet; retry.
  served=""
  for _ in $(seq 12); do
    served=$(served_serial) && [ "$served" = "$new" ] && break
    sleep 5
  done
  [ -n "$served" ] || { echo "could not read the served certificate after renewal"; return 1; }
  [ "$served" = "$new" ] || { echo "served serial $served is not the renewed $new"; return 1; }
  # Exactly one restart, caused by the probe: watch past three more probe periods.
  sleep 75
  n=$(registry_restarts)
  [ "$n" = $((restarts_before + 1)) ] || { echo "expected exactly one restart after renewal, got $((n - restarts_before))"; return 1; }
  k -n "$NAMESPACE" get events --field-selector "involvedObject.name=$(registry_pod),reason=Unhealthy" -o jsonpath='{.items[*].message}' \
    | grep -q "serving certificate changed on disk" || { echo "the restart was not caused by the certificate liveness probe"; return 1; }
  log "renewal: serial $old -> $new, registry restarts $restarts_before -> $n"
  pixi_install client-a "$WORKER1" "[\"$M\"]" || { echo "install after renewal failed"; return 1; }
}

# ttl-expiry runs after push-refused: it leaves storage empty, and push-refused's
# "nothing changed" check needs stored content to mean anything.
ALL_CASES=(cold warm expired mirror-down missing-upstream solve late-version push-refused ttl-expiry netpol cert-renewal)
cases=("$@")
[ ${#cases[@]} -gt 0 ] || cases=("${ALL_CASES[@]}")

failed=0
for c in "${cases[@]}"; do
  fn="case_${c//-/_}"
  if ! declare -F "$fn" >/dev/null; then echo "FAIL $c: unknown case"; failed=1; continue; fi
  log "case $c"
  rc=0; reason=$("$fn") || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "PASS $c"
  elif [ "$rc" -eq 3 ]; then
    echo "SKIP $c: ${reason#SKIP: }"
  else
    echo "FAIL $c: ${reason:-see output above}"
    failed=1
  fi
done
exit "$failed"
