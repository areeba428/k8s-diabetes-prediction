#!/usr/bin/env bash
# CI/CD stages for the Jenkinsfile. Each stage also runs by hand:
#   scripts/ci.sh preflight|setup|test|build|deploy|retrain|smoke
#
# Jenkins runs as the same user as the terminal, so it shares the kubeconfig,
# the pip cache and the Terraform state (outside the repository, see
# terraform/providers.tf). Port-forwards use their own ports (1808x) so they
# never clash with forwards a person has open on 8085, 5001 and 8088.
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=${KUBE_CONTEXT:-diabetes}
K="kubectl --context $CTX"
TF_STATE=${TF_STATE:-$HOME/.local/state/k8s-diabetes-prediction/terraform.tfstate}
export TF_PLUGIN_CACHE_DIR=${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}
export TF_IN_AUTOMATION=1
KFP_PORT=${KFP_PORT:-18085}
MLFLOW_PORT=${MLFLOW_PORT:-18001}
LB_PORT=${LB_PORT:-18088}
mkdir -p reports

# forward <namespace> <service> <local>:<remote> <health-path>
# Starts a port-forward that ends with this script, and waits until it answers.
FORWARDS=()
trap 'for p in "${FORWARDS[@]}"; do kill "$p" 2>/dev/null || true; done' EXIT
forward() {
  $K -n "$1" port-forward "svc/$2" "$3" >/dev/null 2>&1 &
  FORWARDS+=("$!")
  local port=${3%%:*}
  for _ in $(seq 1 60); do
    curl -s -o /dev/null "http://localhost:$port$4" && return 0
    sleep 1
  done
  echo "port-forward to $1/$2 did not come up" >&2
  return 1
}

tf() { terraform -chdir=terraform "$@"; }

case "${1:?stage}" in
  preflight)
    # Only the diabetes cluster; never start or touch other profiles.
    $K get nodes
    ready=$($K get nodes --no-headers | awk '$2=="Ready"' | wc -l)
    [ "$ready" -eq 2 ] || { echo "expected 2 Ready nodes, got $ready" >&2; exit 1; }
    for ns in kubeflow mlflow serving package-cache; do
      $K -n "$ns" get deploy --no-headers | awk -v ns="$ns" '{print ns": "$1" "$2}'
    done
    ;;

  setup)
    [ -x .venv/bin/python ] || python3 -m venv .venv
    .venv/bin/pip install --quiet --disable-pip-version-check -r requirements-dev.txt
    .venv/bin/pip freeze > reports/pip-freeze.txt
    ;;

  test)
    .venv/bin/python -m pytest tests -q -p no:cacheprovider -W ignore \
      --junitxml=reports/junit.xml
    ;;

  build)
    # Build: the Kubeflow pipeline package and a reviewed Terraform plan.
    .venv/bin/python -W ignore pipeline/diabetes_pipeline.py
    cp pipeline/compiled/diabetes_pipeline.yaml reports/
    tf fmt -check -recursive
    tf init -input=false -no-color -backend-config="path=$TF_STATE" >/dev/null
    tf validate -no-color
    # The state is shared with people working in the terminal: wait for its lock.
    tf plan -input=false -no-color -lock-timeout=10m -out=tfplan | tee reports/terraform-plan.txt
    ;;

  deploy)
    tf apply -input=false -no-color -lock-timeout=10m tfplan
    $K -n serving rollout status deploy/diabetes-model --timeout=600s
    $K -n serving rollout status deploy/nginx-lb --timeout=300s
    ;;

  retrain)
    # Train and register a new version, promote it if it passes the gate,
    # and restart the model servers so they load the new champion.
    forward kubeflow ml-pipeline-ui "$KFP_PORT:80" /apis/v2beta1/healthz
    .venv/bin/python -W ignore pipeline/run_pipeline.py --host "http://localhost:$KFP_PORT"
    forward mlflow mlflow "$MLFLOW_PORT:5000" /health
    MLFLOW_TRACKING_URI="http://localhost:$MLFLOW_PORT" \
      .venv/bin/python -W ignore scripts/promote_model.py | tee reports/promotion.txt
    $K -n serving rollout restart deploy/diabetes-model
    $K -n serving rollout status deploy/diabetes-model --timeout=600s
    ;;

  smoke)
    # Real predictions through NGINX; fails unless more than one pod answers.
    forward serving nginx-lb "$LB_PORT:80" /healthz
    # The frontend page is served at / by the same NGINX.
    curl -sf "http://localhost:$LB_PORT/" | grep -q '<title>Diabetes risk prediction</title>'
    echo "frontend: http://localhost:$LB_PORT/ serves the prediction page"
    LB_URL="http://localhost:$LB_PORT" KUBE_CONTEXT="$CTX" \
      scripts/prove_load_balancing.sh "${SMOKE_REQUESTS:-12}" | tee reports/load-balancing.txt
    ;;

  *)
    echo "unknown stage: $1" >&2
    exit 2
    ;;
esac
