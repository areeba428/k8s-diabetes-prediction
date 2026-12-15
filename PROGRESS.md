# Progress

Resume from this file. Requirements and working rules are in `CLAUDE.md`.

Do not touch `~/fraud-detection` or the `fraud-detection` Minikube profile. Keep it stopped. The default `minikube` profile no longer exists (found missing on 2026-12-14, after the user's disk cleanup). Jenkins is stopped and disabled at boot until phase 7.

## Current phase

Phase 8 is done. Every requirement in `CLAUDE.md` is built. Phase 9 has started: `README.md` is written. Still to do (by the user): the browser check of the frontend, screenshots in `docs/screenshots/`, and the screen recording.

Jenkins is running again (the user ran `sudo systemctl enable --now jenkins` for phase 7); it starts at boot and uses about 1 GB.

## Done

- Phase 0, commit `6cbc057`: folder layout, `.gitignore`, and `data/diabetes.csv` (999 rows, target `diabetes`, about 8.1% positive).
- Phase 1, commit `c8952b0`: Terraform created the `diabetes` profile, the namespaces, and the artifact volume.
- Phase 2, commit `b0b4f1b`: Kubeflow Pipelines 2.18.3 is installed and healthy.
- Phase 3, commit `5b89f21`: MLflow 2.22.1 tracking server and registry, managed by Terraform.
- Phase 4, commit `3b26b93`: Kubeflow pipeline trained, evaluated and registered `diabetes-classifier` version 1 (Staging).
- Phase 5, commit `1c19a3d`: version 1 promoted to Production with the `champion` alias.
- Phase 6, commit `e07e371`: 3 model replicas behind NGINX, managed by Terraform; proof that all 3 pods answer.
- Phase 7, commits `e542dea` and `a03c3af`: Jenkins job `k8s-diabetes-prediction` tests, builds and deploys; build 1 SUCCESS.
- Phase 8, commits `0cff42e` and `59cfd96`: HTML frontend served by NGINX; Jenkins build 3 SUCCESS.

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

### Phase 8, verified 2026-12-15

- `frontend/index.html`: one page, no external libraries or CDNs. A form for the 8 features (dropdowns for gender, hypertension, heart disease and the 6 smoking categories from the data; number fields with ranges), a button that fills a real diabetic row from the dataset, and a result panel with the decision, the probability, and the model pod that answered (`X-Served-By`). Version-specific numbers (threshold 61.2%, test metrics) are labelled as model version 1. It says it is not a medical device.
- Terraform: `kubernetes_config_map_v1.frontend` holds the page (`file("../frontend/index.html")`), mounted into NGINX at `/usr/share/nginx/html`. NGINX serves it at `/` (any unknown path falls back to it) and proxies only `/invocations`, `/ping`, `/health` and `/version` to the model pods. NGINX restarts when the page or its config changes (sha annotations). Applied: 1 added, 2 changed; model pods untouched.
- Checks through `localhost:8088`: `GET /` returns 200 text/html, byte-identical to `frontend/index.html`. `/version` returns 2.22.1 from a model pod. Diabetic row (`Female,44,...,6.5,200`) 0.7631, prediction 1; non-diabetic row (`Male,28,...,5.7,158`) 0.1189, prediction 0. Load balancing still 3 of 3 pods.
- New test `test_frontend_sends_the_model_features` keeps the form fields, the request columns and the smoking categories in step with the model (7 tests in total). The CI smoke stage now also checks that the page is served.
- Not verified here: the page's JavaScript was not executed (no Node.js or browser in WSL). The request it builds was tested with curl. The user should open `http://localhost:8088/` and press Predict.
- Jenkins build 2 FAILED in Deploy with "Error acquiring the state lock": it ran while a terminal `terraform apply` held the shared state's lock. CI now uses `-lock-timeout=10m` for plan and apply (`59cfd96`).
- Jenkins build 3 (revision `59cfd96`): SUCCESS. 7 tests passed; plan "No changes"; apply 0/0/0; smoke test serves the page and all 3 pods answer. Console output in `docs/jenkins-build-3.txt`.

### Phase 7, verified 2026-12-15

- `Jenkinsfile` calls `scripts/ci.sh` stages, so every stage also runs by hand: Preflight (2 Ready `diabetes` nodes, deployments), Setup (`.venv` from `requirements-dev.txt`; packages come from the pip cache), Test (6 pytest tests, JUnit XML), Build (compile the Kubeflow pipeline, `terraform fmt -check`, `validate`, `plan -out tfplan`), Deploy (`terraform apply tfplan`, rollout status), Retrain (only with `RETRAIN=true`: Kubeflow run, `promote_model.py`, model server restart), Smoke test (`prove_load_balancing.sh 12` through NGINX). Reports are archived from `reports/`.
- Polls GitHub every 5 minutes (`pollSCM('H/5 * * * *')`), so a push to `main` triggers a build. `disableConcurrentBuilds`, 90-minute timeout.
- Port-forwards in CI use 18085, 18001 and 18088, so they never clash with a person's 8085, 5001 and 8088. They are stopped when the stage ends.
- Terraform state moved out of the repository to `~/.local/state/k8s-diabetes-prediction/terraform.tfstate` (`backend "local" {}` in `providers.tf`; path given at init with `-backend-config`). Jenkins runs as `reeba`, so it shares this state, the kubeconfig and the pip cache. Migrated with `terraform init -migrate-state`; 16 resources, plan unchanged. The old `terraform/terraform.tfstate` is still there and is stale; do not use it.
- `~/.terraform.d/plugin-cache` holds the Kubernetes provider 3.6.0 (`TF_PLUGIN_CACHE_DIR`), so workspaces do not download it.
- Job `k8s-diabetes-prediction` created from `jenkins/k8s-diabetes-prediction.xml` by `jenkins/create_job.sh` (needs `JENKINS_AUTH=user:token`). The older job `Diabetes-MLOps` on this Jenkins belongs to a different project; it was not touched, and this job's name was chosen so it cannot collide with it.
- Before Jenkins, every stage except Retrain passed in a clean copy of the repository.
- Build 1 (`RETRAIN=false`, revision `e542dea`): SUCCESS in 224 s. Test 6 passed; plan "No changes"; apply 0/0/0; smoke test 4 / 4 / 4 across the 3 model pods. Console output saved in `docs/jenkins-build-1.txt`.
- A `RETRAIN=true` build has not been run yet. It would register version 2 and make it the champion if it passes the gate.

### Phase 6, verified 2026-12-15

Terraform (`main.tf`) in namespace `serving`:

- `kubernetes_deployment_v1.model` (`diabetes-model`): 3 replicas of `mlflow models serve --model-uri models:/diabetes-classifier@champion --env-manager local --workers 1` in `ghcr.io/mlflow/mlflow:v2.22.1`, which has the exact packages the model was trained with, so nothing is installed. Startup, readiness and liveness probes on `/ping`; requests 250m CPU / 384Mi, limits 1 CPU / 1Gi. Rolling update with `max_unavailable = 0`, `progress_deadline_seconds = 3600`.
- `kubernetes_service_v1.model_pods` (`diabetes-model-pods`): headless, so DNS returns every ready model pod.
- `kubernetes_config_map_v1.nginx` + `kubernetes_deployment_v1.nginx` + `kubernetes_service_v1.nginx` (`nginx-lb`, `nginx:1.29-alpine`): upstream `server diabetes-model-pods...:8080 resolve` with `resolver kube-dns valid=5s`, so NGINX round-robins across the pods and picks up restarted ones. It adds `X-Served-By: <pod-ip>:8080` to each response and logs `upstream=` per request. Probes on `/healthz`, limits 500m / 128Mi.

Proof (`scripts/prove_load_balancing.sh 30`, saved in `docs/load-balancing-proof.txt`): 30 POSTs to `/invocations` through NGINX, answered 10 / 10 / 10 by `diabetes-model-6dbc977d8b-4w79h`, `-2hjtp`, `-tnplp`, strictly in turn. Deployment 3/3 ready, `terraform plan` shows no differences. Prediction for the two sample rows matches the phase 5 in-cluster check exactly: 0.7314 and 0.7631, both `prediction: 1`.

To call it:

```bash
kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80 &
curl -i -H 'Content-Type: application/json' localhost:8088/invocations -d '{"dataframe_split": {"columns": ["gender","age","hypertension","heart_disease","smoking_history","bmi","HbA1c_level","blood_glucose_level"], "data": [["Female",44,0,0,"never",19.31,6.5,200]]}}'
```

All 3 replicas run on `diabetes-m02` (Terraform variable `model_node`). Why:

- Copying the MLflow image from `diabetes-m02` to the control-plane node failed: a layer blob there is truncated (21,397,504 of 21,478,422 bytes), left by the 2026-12-14 17:17 crash during the first pull. The unpacked image still runs.
- Pulling it on the control-plane node ran at 64-300 KB/s and had not finished after 29 minutes. The first attempt also hit the default 10-minute progress deadline, which made Terraform taint the Deployment; it was untainted, not recreated.
- The user chose to pin all 3 replicas to `diabetes-m02` instead of waiting. A `crictl pull` of the image on the control-plane node may still be running. Once `docker exec diabetes crictl images | grep mlflow` shows it, set `model_node = ""` to spread the replicas over both nodes.

Memory with everything running: `diabetes` 2.3 GiB and `diabetes-m02` about 3.3 GiB of 4 GiB each.

### Phase 5, verified 2026-12-15

- `scripts/promote_model.py` promotes the newest Staging version (or `--version N`). It refuses unless the version is in Staging and its tagged test metrics pass the gate (PR-AUC >= 0.50, recall >= 0.70). It moves the version to Production with `archive_existing_versions=True`, sets the `champion` alias, tags `promoted_at`, and reads both back.
- Ran with `MLFLOW_TRACKING_URI=http://localhost:5001`. Output: `diabetes-classifier version 1: stage Production, alias @champion, run ccb97a261104428e9aa86a79b531fdd3`.
- REST check: `registered-models/get` shows aliases `[{champion: 1}]` and latest version 1 in Production; `registered-models/alias?alias=champion` returns version 1, Production, same run.
- In-cluster load check (MLflow image on `diabetes-m02`, so scikit-learn 1.7.0 matches training): `models:/diabetes-classifier@champion` loads run `ccb97a26...` and predicts. A diabetic row from the dataset (`Female,44,...,HbA1c 6.5, glucose 200`) gives probability 0.7631, prediction 1. A non-diabetic row (`Female,80,...,HbA1c 6.6, glucose 140`) gives 0.7314, prediction 1: a false alarm of the kind the 0.52 test precision describes.

### Phase 4, verified 2026-12-15

Pipeline `diabetes-training` (`pipeline/diabetes_pipeline.py`), KFP run `e0899382-f506-40eb-91e1-fe87e343f7e6`: SUCCEEDED. MLflow experiment `diabetes-prediction`, run `ccb97a261104428e9aa86a79b531fdd3`.

| Step | What it does | Result |
|---|---|---|
| preprocess | Downloads `data/diabetes.csv` as committed in `6cbc057`, checks SHA-256 and schema, stratified 75/25 split (seed 42) | 999 rows, 0 duplicates. Train 749 (61 positive), test 250 (20 positive) |
| train | 3 candidates, 5x3 repeated stratified CV on the training set only, picked by mean PR-AUC. Threshold: highest out-of-fold F1 with out-of-fold recall >= 0.80 | CV PR-AUC: logistic regression 0.810, gradient boosting 0.798, random forest 0.788. Selected logistic regression (balanced class weights), threshold 0.6119 |
| evaluate | Loads the logged MLflow model and scores the held-out test set once | See below |
| register | Quality gate fixed before the first run: PR-AUC >= 0.50 and recall >= 0.70 and PR-AUC > prevalence | Passed. `diabetes-classifier` version 1, stage Staging, tagged with test metrics and the KFP run id |

Test set (250 rows, 20 positive, no-skill PR-AUC = 0.08):

| PR-AUC | Recall | Precision | F1 | ROC-AUC | TP | FP | FN | TN |
|---|---|---|---|---|---|---|---|---|
| 0.8397 | 0.8500 | 0.5152 | 0.6415 | 0.9761 | 17 | 16 | 3 | 214 |

Reading: the model finds 17 of 20 diabetic patients. About half of its positive flags are false alarms; the threshold favours recall because a missed diagnosis costs more. With 20 positives in the test set, one patient moves recall by 0.05.

The logged model is a pyfunc that takes the 8 raw features (numeric ones as doubles) and returns `probability` and `prediction` at the tuned threshold. Its requirements: `mlflow==2.22.1 scikit-learn==1.7.0 pandas==2.2.3 numpy==2.2.6 cloudpickle==3.1.1`.

How the steps run:

- Base image `ghcr.io/mlflow/mlflow:v2.22.1`, which already holds every package the steps use, pinned to node `diabetes-m02` (which has the image) with `kfp-kubernetes`.
- KFP installs only `kfp==2.18.3 --no-deps` in each pod, from the in-cluster package cache (`package-cache` namespace, Terraform) with `PIP_NO_INDEX=1`. Nothing comes from PyPI at run time.
- Caching is off, so every run trains for real.

To run it again:

```bash
kubectl --context diabetes -n kubeflow port-forward svc/ml-pipeline-ui 8085:80 &
kubectl --context diabetes -n mlflow port-forward svc/mlflow 5001:5000 &
.venv/bin/python pipeline/run_pipeline.py
```

Local tests: `.venv/bin/python -m pytest tests` (6 tests: dataset hash, split, end-to-end train/evaluate/register with a local MLflow store, gate refusal, compile). Local tools are in `requirements-dev.txt`.

Problems met in phase 4, so they are not repeated:

- Runs 1 and 2 failed in the driver (`flag provided but not defined: -type`). Phase 2 had installed the `env/dev` overlay, which sets `V2_DRIVER_IMAGE` and `V2_LAUNCHER_IMAGE` to `:master`. Fixed by applying `env/platform-agnostic` at 2.18.3; a server-side diff showed only those two values change. Run 2 still failed because the old API server pod took it during the restart.
- Runs 3 and 4 failed while pip downloaded packages from PyPI (read timeout, broken pipe; about 0.5 MB/s, later about 4 KB/s). That is why the steps now use the MLflow image and the package cache. KFP's `set_retry` did not retry the failed step on this install.
- Unregistered MLflow runs from runs 3 and 4 (`e6f35bbb...` and one more) remain in the experiment; they were trained but failed before registration.
- Leftovers from the `env/dev` install that the pipeline does not use: `proxy-agent` (scaled to 0) and `controller-manager`. Remove only with the user's approval.

Phase 2 install commands (note: `env/dev` was a mistake, see phase 4; use `env/platform-agnostic`):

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
- Jenkins stopped and disabled at boot (`sudo systemctl stop jenkins && sudo systemctl disable jenkins`). Re-enabled for phase 7 on 2026-12-15.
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
| Kubeflow Pipelines and kfp | 2.18.3 | Installed (`env/platform-agnostic`; driver and launcher 2.18.3). Argo Workflows v4.1.7 runs on Kubernetes 1.37. kfp-kubernetes 2.18.3 locally. |
| MLflow | 2.22.1 | Running in `mlflow`. Docs for 2.22.1 still have Staging and Production stages and the `champion` alias. |
| ingress-nginx | v1.15.1 | Not installed yet. End-to-end tests cover Kubernetes 1.31–1.35 only. Install it in phase 6 and prove it routes. |

## How to open services from Windows

WSL forwards localhost. Use `http://localhost:<port>` in Chrome or Edge.

- Kubeflow Pipelines UI: `kubectl --context diabetes -n kubeflow port-forward svc/ml-pipeline-ui 8085:80`, then `http://localhost:8085`
- MLflow: `kubectl --context diabetes -n mlflow port-forward svc/mlflow 5001:5000`, then `http://localhost:5001`
- Frontend and model API through NGINX: `kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80`, then `http://localhost:8088/` (page) and `http://localhost:8088/invocations` (API)
- Jenkins: `http://localhost:8080/job/k8s-diabetes-prediction/`

## Remaining phases

9. ~~README~~ (done: `README.md`, every number checked against the run, the proof file and the cluster). Screenshots, screen recording.

## Next session

1. Read this file. Check `free -h`; it should show about 9.7 GiB total.
2. If the profile is stopped, run `minikube start -p diabetes` only. Do not start the other profiles.
3. Confirm `kubectl --context diabetes get nodes` shows both nodes Ready, every pod in `kubeflow` is Running, and `mlflow` is 1/1. Right after a start, the CSI driver takes about a minute to register; pods with volumes wait in ContainerCreating until then.
4. Finish the wrap-up: screenshots, recording.
