# Progress

Resume from this file. Do not touch `~/fraud-detection`, the `fraud-detection` Minikube profile, or the default `minikube` profile. Jenkins is already running on port 8080; leave it there.

## Current phase

Phase 1 is done. Next is phase 2: install Kubeflow Pipelines 2.18.3 and wait until every pod is Running.

## Done

- Phase 0, commit `6cbc057`: folder layout, `.gitignore`, and `data/diabetes.csv` (999 rows, target `diabetes`, about 8.1% positive).
- Phase 1: Terraform created the `diabetes` profile and the namespaces and artifact volume.

Verified after apply:

- `minikube profile list`: `diabetes` is OK, 2 nodes, Kubernetes v1.37.0. `fraud-detection` and `minikube` are Stopped.
- Nodes `diabetes` (control-plane, 192.168.67.2) and `diabetes-m02` (192.168.67.3) are Ready.
- Namespaces `kubeflow`, `mlflow`, and `serving` are Active.
- PVC `mlflow/mlflow-artifacts` is Bound, 5Gi, `csi-hostpath-sc`, ReadWriteOnce.
- Terraform state lists `terraform_data.minikube_cluster`, the three namespaces, and `kubernetes_persistent_volume_claim_v1.mlflow_artifacts`. State is gitignored.

## Machine

- WSL: 11 GiB RAM, 4 GiB swap. After the cluster started, about 3.2 GiB was in use and swap was unused.
- Docker Engine inside WSL. Do not install Docker Desktop.
- Each node has 2 CPUs and 4096 MB. Minikube applies memory per node, so the cluster uses about 8 GiB.
- Host ports reserved for later forwards: Kubeflow UI 8085, MLflow 5001, app 8088. Jenkins stays on 8080.

## Version check

| Piece | Pin | Result |
|---|---|---|
| Terraform | 1.17.2 | Installed. Kubernetes provider pinned to 3.6.0. |
| Minikube | 1.39.0 | Installed. Its stable Kubernetes is v1.37.0. |
| Kubernetes | v1.37.0 | Running. kubectl client is 1.37.2. |
| Kubeflow Pipelines and kfp | 2.18.3 | Not installed yet. Same release. Argo Workflows 4.1.7 is tested on Kubernetes 1.34.9 and 1.36.2. 1.37 is one minor newer; Argo uses stable Pod and ConfigMap APIs. |
| MLflow | 2.22.1 | Not installed yet. Docs for 2.22.1 still have Staging and Production stages and the `champion` alias. |
| ingress-nginx | v1.15.1 | Not installed yet. End-to-end tests cover Kubernetes 1.31–1.35 only. There is no newer community release. It uses the stable Ingress API. Install it in phase 6 and prove it routes. |

## How to open services from Windows

WSL forwards localhost. Use `http://localhost:<port>` in Chrome or Edge.

- Jenkins: `http://localhost:8080`
- Kubeflow Pipelines UI, after phase 2: `http://localhost:8085`
- MLflow, after phase 4: `http://localhost:5001`
- App, after phase 6: `http://localhost:8088`

## Next session

1. Read this file and confirm `kubectl --context diabetes get nodes` shows both nodes Ready. If the profile is stopped, run `minikube start -p diabetes` only. Do not start the other profiles.
2. Install Kubeflow Pipelines 2.18.3:

```bash
export PIPELINE_VERSION=2.18.3
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/cluster-scoped-resources?ref=$PIPELINE_VERSION"
kubectl --context diabetes wait --for condition=established --timeout=60s crd/applications.app.k8s.io
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/env/dev?ref=$PIPELINE_VERSION"
```

3. Wait until every pod in `kubeflow` is Running. The `kubeflow` namespace already exists.
4. Forward the UI to port 8085, not 8080.
5. Update this file and commit before starting the training pipeline.

The model Deployment is not in Terraform yet. Add it only after a real image exists.
