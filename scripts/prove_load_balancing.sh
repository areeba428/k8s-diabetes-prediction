#!/usr/bin/env bash
# Send real prediction requests through the NGINX load balancer and show which
# model pod answered each one. NGINX adds an X-Served-By header with the
# upstream pod's address; this maps addresses to pod names and nodes.
#
# Usage: scripts/prove_load_balancing.sh [requests]   (default 30)
# Needs: kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80
set -euo pipefail
N=${1:-30}
URL=${LB_URL:-http://localhost:8088}
CTX=${KUBE_CONTEXT:-diabetes}

# One real non-diabetic row and one real diabetic row from data/diabetes.csv.
BODY='{"dataframe_split": {"columns": ["gender","age","hypertension","heart_disease","smoking_history","bmi","HbA1c_level","blood_glucose_level"], "data": [["Female",80,0,1,"never",25.19,6.6,140], ["Female",44,0,0,"never",19.31,6.5,200]]}}'

declare -A pod_of node_of ready_of count
while read -r name ip node ready; do
  pod_of[$ip]=$name; node_of[$ip]=$node; ready_of[$ip]=$ready
done < <(
  kubectl --context "$CTX" -n serving get pods -l app.kubernetes.io/name=diabetes-model --no-headers \
    -o custom-columns='NAME:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName,READY:.status.containerStatuses[0].ready')

echo "Model pods:"
for ip in "${!pod_of[@]}"; do printf '  %-40s %-15s %-14s ready=%s\n' "${pod_of[$ip]}" "$ip" "${node_of[$ip]}" "${ready_of[$ip]}"; done
echo

first=""
for i in $(seq 1 "$N"); do
  resp=$(curl -s -D - -o /tmp/lb_body.$$ -H 'Content-Type: application/json' -d "$BODY" "$URL/invocations")
  status=$(echo "$resp" | head -1 | awk '{print $2}')
  served=$(echo "$resp" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-served-by"{print $2}')
  ip=${served%%:*}
  [ "$status" = "200" ] || { echo "request $i: HTTP $status from $served" >&2; cat /tmp/lb_body.$$ >&2; exit 1; }
  count[$ip]=$(( ${count[$ip]:-0} + 1 ))
  [ -z "$first" ] && first=$(cat /tmp/lb_body.$$)
  printf 'request %2d -> %-40s (%s)\n' "$i" "${pod_of[$ip]:-unknown pod $ip}" "${node_of[$ip]:-?}"
done
rm -f /tmp/lb_body.$$

echo
echo "Prediction (non-diabetic row, diabetic row): $first"
echo
echo "Requests answered per pod:"
for ip in "${!count[@]}"; do printf '  %-40s %-14s %3d\n' "${pod_of[$ip]:-$ip}" "${node_of[$ip]:-?}" "${count[$ip]}"; done
distinct=${#count[@]}
echo "Distinct pods answering: $distinct of ${#pod_of[@]}"
[ "$distinct" -ge 2 ]
