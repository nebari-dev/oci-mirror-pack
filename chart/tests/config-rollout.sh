#!/usr/bin/env bash
# A config change must roll the pod: the Deployment's checksum/config
# annotation has to change when the rendered registry config changes (here the
# upstream and the storage backend), and stay the same when it does not.
set -euo pipefail
cd "$(dirname "$0")/../.."
sum() {
    helm template t chart/ -f chart/tests/required-values.yaml "$@" \
        | yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations["checksum/config"]'
}
a=$(sum)
b=$(sum --set upstream.url=https://quay.io)
c=$(sum -f chart/tests/s3-values.yaml)
d=$(sum)
[ -n "$a" ] && [ "$a" != "null" ] || { echo "no checksum/config annotation"; exit 1; }
[ "$a" != "$b" ] || { echo "upstream.url change did not change checksum/config"; exit 1; }
[ "$a" != "$c" ] || { echo "storage change did not change checksum/config"; exit 1; }
[ "$a" = "$d" ] || { echo "checksum/config is not stable across renders"; exit 1; }
echo "config changes roll the pod"
