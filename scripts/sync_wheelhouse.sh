#!/usr/bin/env bash
# Copy ./wheelhouse into the in-cluster package cache (Terraform creates it),
# then check that the cache lists every file.
set -euo pipefail
cd "$(dirname "$0")/.."
CTX=${KUBE_CONTEXT:-diabetes}
K="kubectl --context $CTX -n package-cache"

[ -n "$(ls wheelhouse/*.whl 2>/dev/null)" ] || { echo "wheelhouse is empty: run scripts/build_wheelhouse.sh" >&2; exit 1; }
$K rollout status deploy/package-cache --timeout=120s
pod=$($K get pods -l app.kubernetes.io/name=package-cache -o jsonpath='{.items[0].metadata.name}')

tar cf - -C wheelhouse . | $K exec -i "$pod" -- tar xf - -C /wheels

local_count=$(ls wheelhouse/*.whl | wc -l)
served=$($K exec "$pod" -- python -c "import urllib.request,re; print(len(set(re.findall(r'href=\"([^\"]+\.whl)\"', urllib.request.urlopen('http://localhost:8000/').read().decode()))))")
echo "local wheels: $local_count, served by cache: $served"
[ "$local_count" = "$served" ]
