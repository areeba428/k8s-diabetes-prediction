# Progress

Resume from this file. Requirements and working rules are in `CLAUDE.md`.

Do not touch `~/fraud-detection` or the `fraud-detection` Minikube profile. Keep it stopped. The default `minikube` profile no longer exists (found missing on 2026-12-14, after the user's disk cleanup). Jenkins is stopped and disabled at boot until phase 7.

## Current phase

Phase 3 is done. Next is phase 4: the Kubeflow pipeline (preprocess, train, evaluate, register) logging to MLflow.

## Done

- Phase 0, commit `6cbc057`: folder layout, `.gitignore`, and `data/diabetes.csv` (999 rows, target `diabetes`, about 8.1% positive).
- Phase 1, commit `c8952b0`: Terraform created the `diabetes` profile, the namespaces, and the artifact volume.
- Phase 2, commit `b0b4f1b`: Kubeflow Pipelines 2.18.3 is installed and healthy.
- Phase 3: MLflow 2.22.1 tracking server and registry, managed by Terraform.

### Phase 1, verified after apply

- `minikube profile list`: `diabetes` is OK, 2 nodes, Kubernetes v1.37.0. `fraud-detection` and `minikube` are Stopped.
- Nodes `diabetes` (control-plane, 192.168.67.2) and `diabetes-m02` (192.168.67.3) are Ready.
- Namespaces `kubeflow`, `mlflow`, and `serving` are Active.
- PVC `mlflow/mlflow-artifacts` is Bound, 5Gi, `csi-hostpath-sc`, ReadWriteOnce.
- Terraform state lists `terraform_data.minikube_cluster`, the three namespaces, and `kubernetes_persistent_volume_claim_v1.mlflow_artifacts`. State is gitignored.

### Phase 2, verified 2026-12-14

- Installed from the pinned `env/dev` manifests (commands below), before the crashes.
- `localhost:8085/apis/v2beta1/healthz` returns `apiServerReady: true`, API server and frontend tag `2.18.3`, single-user, pipeline store `database`.
- UI on `http://localhost:8085` returns HTTP 200.
- Pods in `kubeflow`: 15 Running, 1 Completed (`ml-pipeline-ui-signing-key-init`). Every Deployment is at full replicas except `proxy-agent`.
- `proxy-agent` is scaled to 0 on purpose. It is Google Cloud's inverse-proxy agent: it queries `metadata.google.internal` and crash-loops on Minikube. Nothing was deleted. To undo: `kubectl --context diabetes -n kubeflow scale deploy/proxy-agent --replicas=1`.
- The `kubeflow` namespace keeps the manifest's own Pod Security labels: `enforce=baseline`, `warn=restricted`. An earlier uncommitted Terraform change made it `privileged` only so `proxy-agent` could run; that change was discarded.
- `terraform plan` reports no differences.
- Volumes: `kubeflow/mysql-pv-claim` 20Gi `csi-hostpath-sc`, `kubeflow/seaweedfs-pvc` 20Gi `standard`. Both Bound.
- Memory with the cluster and Kubeflow running: about 3.4 GiB used of 9.7 GiB.

### Phase 3, verified 2026-12-14

- Terraform resources `kubernetes_deployment_v1.mlflow` and `kubernetes_service_v1.mlflow` in `main.tf`; image pinned by `var.mlflow_image` = `ghcr.io/mlflow/mlflow:v2.22.1`.
- Server: `mlflow server --backend-store-uri sqlite:////mlflow/mlflow.db --artifacts-destination /mlflow/artifacts --serve-artifacts --workers 2`, on the `mlflow-artifacts` PVC. Clients upload and download artifacts over HTTP (`mlflow-artifacts:/...`), so no other pod mounts the volume.
- One replica, `Recreate` strategy (ReadWriteOnce volume, single SQLite writer). Runs on `diabetes-m02`, where the volume lives.
- Resources: requests 250m CPU / 512Mi, limits 1 CPU / 1Gi. Startup, readiness and liveness probes on `/health`, 5 s timeout.
- In-cluster URI (Terraform output `mlflow_tracking_uri`): `http://mlflow.mlflow.svc.cluster.local:5000`. Reached from a pod in `kubeflow`: `/health` returns `OK`.
- `localhost:5001`: `/health` OK, `/version` 2.22.1, UI HTTP 200. Experiments: only `Default`. Registry: empty.
- The database survived a pod restart (`Default` experiment kept its creation time).
- `terraform plan` reports no differences.

Recovery note: WSL died at 17:17 while `terraform apply` was waiting for the MLflow rollout. The Deployment existed in the cluster but its state entry had no instance. Fixed with `terraform import kubernetes_deployment_v1.mlflow mlflow/mlflow`; nothing was recreated. After a crash, run `terraform plan` and look for "will be created" on resources that already exist.

Phase 2 install commands:

```bash
export PIPELINE_VERSION=2.18.3
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/cluster-scoped-resources?ref=$PIPELINE_VERSION"
kubectl --context diabetes wait --for condition=established --timeout=60s crd/applications.app.k8s.io
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/env/dev?ref=$PIPELINE_VERSION"
```

## Shutdowns on 2026-12-14

The machine froze or WSL died four times while Kubeflow was being installed. Cause: host memory.

- The Windows host has 15.8 GB. WSL was allowed 12 GB, which left Windows about 4 GB.
- Windows logged "low virtual memory" (Event 2004) at 10:50, 11:01, 11:13 and 11:27, each naming `vmmemWSL` at 10.8–12.6 GB.
- Three WSL sessions ended at those times with no shutdown sequence. The fourth ended when the PC was powered off from the Start menu at 12:02.
- No Linux OOM kill, kernel panic, Windows crash event, or disk problem.

Fixes applied:

- `C:\Users\areeb\.wslconfig`: `memory=12GB` changed to `memory=10GB`. The original is saved as `.wslconfig.bak-12GB`.
- Jenkins stopped and disabled at boot (`sudo systemctl stop jenkins && sudo systemctl disable jenkins`). Re-enable it in phase 7.
- Cursor is closed while the cluster runs.

WSL died once more at 17:17, with no Windows memory or disk event logged. The user reported C: had dropped to about 1 GB free and cleaned caches and unused Docker images. The WSL disk file `ext4.vhdx` on C: is about 58 GB while about 39 GB is used inside; it does not shrink on its own. The user chose not to work on disk space for now.

## Machine

- WSL: 10 GB cap (9.7 GiB visible), 4 GiB swap, 6 CPUs.
- Docker Engine inside WSL. Do not install Docker Desktop.
- Each node has 2 CPUs and 4096 MB.
- Host ports: Jenkins 8080, Kubeflow UI 8085, MLflow 5001, app 8088.

## Version check

| Piece | Pin | Result |
|---|---|---|
| Terraform | 1.17.2 | Installed. Kubernetes provider pinned to 3.6.0. |
| Minikube | 1.39.0 | Installed. Its stable Kubernetes is v1.37.0. |
| Kubernetes | v1.37.0 | Running. kubectl client is 1.37.2. |
| Kubeflow Pipelines and kfp | 2.18.3 | Installed. Argo Workflows controller v4.1.7 is Running on Kubernetes 1.37. |
| MLflow | 2.22.1 | Running in `mlflow`. Docs for 2.22.1 still have Staging and Production stages and the `champion` alias. |
| ingress-nginx | v1.15.1 | Not installed yet. End-to-end tests cover Kubernetes 1.31–1.35 only. Install it in phase 6 and prove it routes. |

## How to open services from Windows

WSL forwards localhost. Use `http://localhost:<port>` in Chrome or Edge.

- Kubeflow Pipelines UI: `kubectl --context diabetes -n kubeflow port-forward svc/ml-pipeline-ui 8085:80`, then `http://localhost:8085`
- MLflow: `kubectl --context diabetes -n mlflow port-forward svc/mlflow 5001:5000`, then `http://localhost:5001`
- App, after phase 6: `http://localhost:8088`
- Jenkins, after phase 7: `http://localhost:8080`

## Remaining phases

4. Kubeflow pipeline: preprocess, train, evaluate, register. Report real recall, precision, F1, PR-AUC.
5. Registry: Staging to Production, plus the `champion` alias.
6. Serving Deployment: 3 replicas, probes, resource limits, managed by Terraform. NGINX load balancing with proof that different pods answer.
7. Jenkins pipeline: test, build, deploy.
8. Last: simple HTML frontend for predictions.
9. README, screenshots, screen recording, push to GitHub.

## Next session

1. Read this file. Check `free -h`; it should show about 9.7 GiB total.
2. If the profile is stopped, run `minikube start -p diabetes` only. Do not start the other profiles.
3. Confirm `kubectl --context diabetes get nodes` shows both nodes Ready, every pod in `kubeflow` is Running, and `mlflow` is 1/1. Right after a start, the CSI driver takes about a minute to register; pods with volumes wait in ContainerCreating until then.
4. Start phase 4.
