# K8s Cluster Deployment: diabetes prediction MLOps pipeline

Dataset: `data/diabetes.csv`, target column `diabetes`, about 8% positive.

Deliverables: the GitHub repo and a screen recording.

## Requirements

- Terraform (`main.tf`, `variables.tf`, `providers.tf`) provisions the infrastructure.
- Minikube profile `diabetes`, 2 nodes.
- Kubeflow Pipelines 2.18.3 with four steps: preprocess, train, evaluate, register.
- MLflow 2.22.1 Model Registry: move the model from Staging to Production and set a `champion` alias.
- MLflow model serving in a Deployment with 3 replicas, liveness and readiness probes, and resource limits.
- NGINX load balancing, with proof that different pods answer requests.
- Jenkins pipeline that tests, builds and deploys.
- Last: a simple HTML frontend for predictions.
- Only real results: no mock or dummy metrics. The positive class is rare, so judge the model by recall, precision, F1 and PR-AUC, not accuracy.

## Working rules

- Inspect before changing anything. Do not delete or reinstall anything without asking the user.
- Do one step at a time. After each step, update `PROGRESS.md` and commit.
- Keep Jenkins and the other Minikube profiles (`minikube`, `fraud-detection`) stopped until they are needed. Never modify them.
- Always pass the profile explicitly: `minikube -p diabetes ...` and `kubectl --context diabetes ...`. A bare `minikube` command acts on a different cluster.
- Memory is the binding constraint: the Windows host has 16 GB and WSL is capped at 12 GB. Check `free -h` before starting heavy work.
- Host ports: Jenkins 8080, Kubeflow UI 8085, MLflow 5001, app 8088.
