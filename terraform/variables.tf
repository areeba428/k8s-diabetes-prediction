variable "minikube_profile" {
  description = "Minikube profile for this project. Other profiles are left alone."
  type        = string
  default     = "diabetes"

  validation {
    condition     = var.minikube_profile == "diabetes"
    error_message = "This stack only manages the diabetes profile."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version Minikube 1.39.0 installs. v1.37.0 is that release's stable version."
  type        = string
  default     = "v1.37.0"
}

variable "node_count" {
  description = "Control-plane node plus workers. Two nodes are required so pod placement can be shown."
  type        = number
  default     = 2
}

variable "cpus_per_node" {
  description = "vCPUs for each node. Two nodes use 4 of the 6 host CPUs and leave room for Jenkins."
  type        = string
  default     = "2"
}

variable "memory_per_node" {
  description = "RAM for each node. Minikube applies this per node, so two nodes use about 8 GiB of the 11 GiB WSL VM."
  type        = string
  default     = "4096mb"
}

variable "disk_size" {
  description = "Disk for each Minikube node."
  type        = string
  default     = "20g"
}

variable "artifact_pvc_size" {
  description = "Size of the volume that will hold the MLflow backend and model artifacts."
  type        = string
  default     = "5Gi"
}

variable "mlflow_image" {
  description = "Official MLflow server image, pinned to the required 2.22.1 release."
  type        = string
  default     = "ghcr.io/mlflow/mlflow:v2.22.1"
}

variable "package_cache_image" {
  description = "Image that serves the pipeline's Python wheels. Same base image as the pipeline steps, so the nodes already hold it."
  type        = string
  default     = "python:3.10-slim"
}

variable "package_cache_size" {
  description = "Volume for the pipeline's Python wheels (about 100-200 MB today)."
  type        = string
  default     = "1Gi"
}

variable "model_uri" {
  description = "Registered model the serving pods load at start-up. The champion alias is moved by scripts/promote_model.py."
  type        = string
  default     = "models:/diabetes-classifier@champion"
}

variable "model_serving_image" {
  description = "Image for the model servers. The official MLflow 2.22.1 image has the exact packages the model was trained with (scikit-learn 1.7.0, pandas 2.2.3, numpy 2.2.6, cloudpickle 3.1.1)."
  type        = string
  default     = "ghcr.io/mlflow/mlflow:v2.22.1"
}

variable "model_replicas" {
  description = "Model server replicas behind NGINX."
  type        = number
  default     = 3
}

variable "nginx_image" {
  description = "NGINX load balancer. 1.27.3 or newer is needed for the 'resolve' upstream parameter."
  type        = string
  default     = "nginx:1.29-alpine"
}

variable "model_node" {
  description = "Node the model replicas run on. Only diabetes-m02 holds the MLflow image: its copy could not be exported (a layer blob was truncated by a crash) and pulling it on the control-plane node over this network did not finish. Set to \"\" to spread replicas over both nodes once both hold the image."
  type        = string
  default     = "diabetes-m02"
}
