# Phase 1 creates the cluster, the namespaces, and the artifact volume.
# The model Deployment is added here only after a real image exists.

resource "terraform_data" "minikube_cluster" {
  input = {
    profile            = var.minikube_profile
    driver             = "docker"
    nodes              = var.node_count
    kubernetes_version = var.kubernetes_version
    cpus               = var.cpus_per_node
    memory             = var.memory_per_node
    disk_size          = var.disk_size
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      profile="${var.minikube_profile}"
      if [[ "$profile" != "diabetes" ]]; then
        echo "Refusing to start profile '$profile'." >&2
        exit 1
      fi
      minikube start \
        --profile="$profile" \
        --driver=docker \
        --nodes=${var.node_count} \
        --kubernetes-version=${var.kubernetes_version} \
        --cpus=${var.cpus_per_node} \
        --memory=${var.memory_per_node} \
        --disk-size=${var.disk_size} \
        --addons=storage-provisioner,default-storageclass,csi-hostpath-driver
      kubectl --context "$profile" wait --for=condition=Ready node --all --timeout=300s
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      profile="${self.output.profile}"
      if [[ "$profile" != "diabetes" ]]; then
        echo "Refusing to delete profile '$profile'." >&2
        exit 1
      fi
      minikube delete --profile="$profile"
    EOT
  }
}

resource "kubernetes_namespace_v1" "kubeflow" {
  metadata {
    name = "kubeflow"
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
    }
  }

  # Kubeflow Pipelines applies its own namespace metadata later.
  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }

  depends_on = [terraform_data.minikube_cluster]
}

resource "kubernetes_namespace_v1" "mlflow" {
  metadata {
    name = "mlflow"
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
    }
  }

  depends_on = [terraform_data.minikube_cluster]
}

resource "kubernetes_namespace_v1" "serving" {
  metadata {
    name = "serving"
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
    }
  }

  depends_on = [terraform_data.minikube_cluster]
}

# Shared by the later MLflow server. One replica mounts it, so ReadWriteOnce
# is enough. csi-hostpath-sc keeps the pod on the node that holds the volume,
# which the default hostPath provisioner does not do on a multi-node cluster.
resource "kubernetes_persistent_volume_claim_v1" "mlflow_artifacts" {
  metadata {
    name      = "mlflow-artifacts"
    namespace = kubernetes_namespace_v1.mlflow.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "mlflow"
    }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "csi-hostpath-sc"
    resources {
      requests = {
        storage = var.artifact_pvc_size
      }
    }
  }

  wait_until_bound = true

  timeouts {
    create = "4m"
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }

  depends_on = [terraform_data.minikube_cluster]
}

output "minikube_profile" {
  description = "Profile this stack started."
  value       = var.minikube_profile
}

output "namespaces" {
  description = "Namespaces created for Kubeflow, MLflow, and model serving."
  value = [
    kubernetes_namespace_v1.kubeflow.metadata[0].name,
    kubernetes_namespace_v1.mlflow.metadata[0].name,
    kubernetes_namespace_v1.serving.metadata[0].name,
  ]
}

output "artifact_pvc" {
  description = "PVC that will store MLflow data and the registered model artifacts."
  value       = "${kubernetes_persistent_volume_claim_v1.mlflow_artifacts.metadata[0].namespace}/${kubernetes_persistent_volume_claim_v1.mlflow_artifacts.metadata[0].name}"
}
