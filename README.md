# K8s Cluster Deployment: diabetes prediction MLOps pipeline

An end-to-end MLOps pipeline on a 2-node Minikube cluster. Terraform provisions the
cluster and every service on it. Kubeflow Pipelines trains and evaluates a diabetes
classifier and registers it in MLflow. The model is promoted from Staging to Production,
served by 3 replicas behind an NGINX load balancer, and reachable from a small HTML
frontend. A Jenkins pipeline tests, builds and deploys the whole stack.

All numbers below come from real runs on this cluster. Nothing is mocked.

## Results

Dataset: `data/diabetes.csv`, 999 patients, 8 features, target `diabetes`. 81 patients
(8.1%) have diabetes, so accuracy would be misleading: a model that always says "no"
scores 92%. The model is chosen and judged by PR-AUC, recall, precision and F1.

The data is split 75/25, stratified, with a fixed seed. Model selection and the decision
threshold use only the training set. The test set is scored once.

| Candidate (5-fold x 3 repeated CV on the training set) | CV PR-AUC |
|---|---|
| **Logistic regression (balanced class weights)**, selected | **0.810** |
| Histogram gradient boosting | 0.798 |
| Random forest | 0.788 |

Registered model `diabetes-classifier` version 1, on the held-out test set
(250 patients, 20 with diabetes):

| PR-AUC | Recall | Precision | F1 | ROC-AUC |
|---|---|---|---|---|
| **0.840** (chance: 0.08) | **0.850** | **0.515** | **0.642** | 0.976 |

| | Predicted diabetes | Predicted no diabetes |
|---|---|---|
| **Has diabetes** | 17 | 3 |
| **No diabetes** | 16 | 214 |

The decision threshold (0.612) is the highest-F1 threshold that still reaches 80% recall
in cross-validation, because missing a diabetic patient costs more than a false alarm.
The price is precision: about half of the positive predictions are false alarms. With
only 20 positive patients in the test set, one patient moves recall by 0.05.

Quality gate, fixed before the first run: register only if test PR-AUC >= 0.50,
recall >= 0.70, and PR-AUC is above chance. Version 1 passed.

## Architecture

```mermaid
flowchart LR
  subgraph TF[Terraform]
    direction LR
    MK[Minikube profile 'diabetes'<br/>2 nodes]
  end

  subgraph KF[namespace kubeflow]
    P[Kubeflow Pipelines 2.18.3<br/>preprocess → train → evaluate → register]
  end

  subgraph ML[namespace mlflow]
    M[MLflow 2.22.1<br/>tracking + Model Registry<br/>Staging → Production, @champion]
  end

  subgraph SV[namespace serving]
    N[NGINX load balancer<br/>+ HTML frontend]
    R1[model replica 1]
    R2[model replica 2]
    R3[model replica 3]
  end

  J[Jenkins<br/>test → build → deploy → smoke test] --> TF
  J -. RETRAIN .-> P
  P -- logs run, registers model --> M
  M -- models:/diabetes-classifier@champion --> R1 & R2 & R3
  U[Browser] --> N
  N -- round-robin --> R1 & R2 & R3
```

| Piece | Where it is defined | What it does |
|---|---|---|
| Cluster | `terraform/main.tf` (`terraform_data.minikube_cluster`) | Minikube profile `diabetes`, 2 nodes, Kubernetes v1.37.0; namespaces `kubeflow`, `mlflow`, `serving`, `package-cache` |
| Training pipeline | `pipeline/diabetes_pipeline.py` | Kubeflow Pipelines v2: preprocess (download pinned data, check SHA-256 and schema, stratified split), train (compare 3 models, pick by CV PR-AUC, tune threshold), evaluate (score the logged MLflow model on the test set), register (quality gate, register in MLflow, move to Staging) |
| Model registry | `terraform/main.tf` (`mlflow` Deployment and Service) | MLflow 2.22.1 tracking server and registry, SQLite backend and artifacts on a persistent volume |
| Promotion | `scripts/promote_model.py` | Moves a Staging version that passes the gate to Production, archives older Production versions, sets the `champion` alias |
| Serving | `terraform/main.tf` (`diabetes-model` Deployment) | 3 replicas of `mlflow models serve` on `models:/diabetes-classifier@champion`; startup, readiness and liveness probes; CPU and memory requests and limits; zero-downtime rolling updates |
| Load balancer | `terraform/main.tf` (`nginx-lb`) | NGINX round-robins across the model pods through a headless Service, re-resolving every 5 s, and adds an `X-Served-By` header naming the pod that answered |
| Frontend | `frontend/index.html` | A single page with no external libraries: patient form, prediction, probability, and the pod that answered. NGINX serves it at `/` |
| CI/CD | `Jenkinsfile`, `scripts/ci.sh` | Preflight, Setup, Test, Build, Deploy, optional Retrain, Smoke test; polls GitHub every 5 minutes |

## Load balancing proof

`scripts/prove_load_balancing.sh` sends real predictions through NGINX and counts which
pod answered each one. 30 requests were answered 10 / 10 / 10 by the three replicas,
strictly in turn (full output: `docs/load-balancing-proof.txt`):

```
Requests answered per pod:
  diabetes-model-6dbc977d8b-4w79h          diabetes-m02    10
  diabetes-model-6dbc977d8b-2hjtp          diabetes-m02    10
  diabetes-model-6dbc977d8b-tnplp          diabetes-m02    10
Distinct pods answering: 3 of 3
```

## Jenkins

Job `k8s-diabetes-prediction` (definition: `jenkins/k8s-diabetes-prediction.xml`). Each
stage calls `scripts/ci.sh <stage>`, so it can also run by hand:

| Stage | What it checks or does |
|---|---|
| Preflight | Both `diabetes` nodes Ready; deployments listed |
| Setup | Python virtualenv from `requirements-dev.txt` |
| Test | 7 pytest tests: dataset hash, stratified split, end-to-end train/evaluate/register with a local MLflow store, gate refusal, pipeline compiles, frontend fields match the model |
| Build | Compile the Kubeflow pipeline package; `terraform fmt -check`, `validate`, `plan` |
| Deploy | `terraform apply` of the reviewed plan; wait for rollouts |
| Retrain (parameter `RETRAIN`) | Run the Kubeflow pipeline, promote the new version if it passes the gate, restart the model servers |
| Smoke test | Frontend is served; real predictions through NGINX; fails unless several pods answer |

Build 3 (`docs/jenkins-build-3.txt`): SUCCESS, 7 tests passed, Terraform "No changes",
the page served, and all 3 pods answered.

## Repository layout

```
terraform/        main.tf, variables.tf, providers.tf: cluster, namespaces, MLflow,
                  package cache, model servers, NGINX, frontend
pipeline/         Kubeflow pipeline (diabetes_pipeline.py) and the script that runs it
scripts/          ci.sh (Jenkins stages), promote_model.py, prove_load_balancing.sh,
                  build_wheelhouse.sh and sync_wheelhouse.sh (package cache)
frontend/         index.html
jenkins/          job definition and create_job.sh
tests/            pytest tests
data/             diabetes.csv
docs/             load-balancing proof and Jenkins build logs
Jenkinsfile       CI/CD pipeline
PROGRESS.md       detailed build log of every phase, with problems met and how they were fixed
```

## How to run it

Requirements: Docker, Minikube 1.39.0, kubectl, Terraform 1.17.x, Python 3.12. The
cluster needs about 8 GB of RAM (2 nodes x 4 GB).

```bash
# 1. Cluster, namespaces, MLflow, package cache, model servers, NGINX, frontend.
#    Terraform state is kept outside the repository so Jenkins can share it.
cd terraform
terraform init -backend-config="path=$HOME/.local/state/k8s-diabetes-prediction/terraform.tfstate"
terraform apply
cd ..

# 2. Kubeflow Pipelines 2.18.3 (standalone, platform-agnostic manifests)
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/cluster-scoped-resources?ref=2.18.3"
kubectl --context diabetes wait --for condition=established --timeout=60s crd/applications.app.k8s.io
kubectl --context diabetes apply -k "github.com/kubeflow/pipelines/manifests/kustomize/env/platform-agnostic?ref=2.18.3"

# 3. Local tools, and the kfp wheel the pipeline pods install from the in-cluster cache
python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
scripts/build_wheelhouse.sh && scripts/sync_wheelhouse.sh

# 4. Train, evaluate and register; then promote to Production as @champion
kubectl --context diabetes -n kubeflow port-forward svc/ml-pipeline-ui 8085:80 &
kubectl --context diabetes -n mlflow port-forward svc/mlflow 5001:5000 &
.venv/bin/python pipeline/run_pipeline.py
MLFLOW_TRACKING_URI=http://localhost:5001 .venv/bin/python scripts/promote_model.py
kubectl --context diabetes -n serving rollout restart deploy/diabetes-model

# 5. Frontend and API, and the load-balancing proof
kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80 &
scripts/prove_load_balancing.sh 30
```

| Service | Address (after the port-forwards above) |
|---|---|
| Frontend | http://localhost:8088/ |
| Prediction API | `POST http://localhost:8088/invocations` |
| Kubeflow Pipelines UI | http://localhost:8085/ |
| MLflow UI | http://localhost:5001/ |
| Jenkins | http://localhost:8080/job/k8s-diabetes-prediction/ |

Example request:

```bash
curl -i -H 'Content-Type: application/json' http://localhost:8088/invocations -d '{
  "dataframe_split": {
    "columns": ["gender","age","hypertension","heart_disease","smoking_history","bmi","HbA1c_level","blood_glucose_level"],
    "data": [["Female",44,0,0,"never",19.31,6.5,200]]}}'
# X-Served-By: 10.244.1.30:8080
# {"predictions": [{"probability": 0.763079864931854, "prediction": 1}]}
```

## Versions

| Component | Version |
|---|---|
| Terraform / Kubernetes provider | 1.17.2 / 3.6.0 |
| Minikube / Kubernetes | 1.39.0 / v1.37.0 (containerd) |
| Kubeflow Pipelines, kfp SDK, kfp-kubernetes | 2.18.3 |
| Argo Workflows (bundled with KFP) | v4.1.7 |
| MLflow (server, pipeline steps, model serving) | 2.22.1 |
| scikit-learn / pandas / numpy (model) | 1.7.0 / 2.2.3 / 2.2.6 |
| NGINX | 1.29-alpine |

## Limitations and notes

- **All 3 model replicas run on one node (`diabetes-m02`).** Only that node holds the
  MLflow image: its local copy could not be exported, and pulling it on the
  control-plane node over the available network did not finish. Setting the Terraform
  variable `model_node = ""` spreads the replicas over both nodes once both hold the image.
- **Pipeline steps run in the MLflow image** and install only `kfp` from an in-cluster
  package cache, because downloads from PyPI on the build machine's network broke
  earlier runs. Every run still trains from scratch (caching is off).
- **Small test set.** 20 positive patients in the test set make recall and precision
  coarse; the cross-validation results on the training set agree with the test results.
- **Only one model version has been trained and promoted.** A Jenkins build with
  `RETRAIN` enabled has not been run yet.
- **The metrics and threshold shown on the frontend** belong to model version 1.
- This is a student project, not a medical device.

`PROGRESS.md` records each phase in detail, including the problems met (for example a
wrong Kubeflow overlay, network failures, and a Terraform state lock in CI) and how
each was fixed.
