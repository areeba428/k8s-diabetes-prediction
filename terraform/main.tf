# Phase 1 creates the cluster, the namespaces, and the artifact volume.
# Phase 3 adds the MLflow tracking server and registry.
# Phase 4 adds the in-cluster Python package cache for the pipeline steps.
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

# MLflow tracking server and Model Registry. The SQLite backend and the
# artifacts both live on the mlflow-artifacts volume. --serve-artifacts makes
# clients upload and download artifacts over HTTP through this server, so
# pipeline and serving pods never mount the volume themselves. The volume is
# ReadWriteOnce and SQLite allows one writer, so this runs one replica and
# uses Recreate so the old pod lets go of the volume first.
resource "kubernetes_deployment_v1" "mlflow" {
  metadata {
    name      = "mlflow"
    namespace = kubernetes_namespace_v1.mlflow.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "mlflow"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "mlflow"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
          "app.kubernetes.io/name"    = "mlflow"
        }
      }

      spec {
        container {
          name              = "mlflow"
          image             = var.mlflow_image
          image_pull_policy = "IfNotPresent"
          command = [
            "mlflow", "server",
            "--host", "0.0.0.0",
            "--port", "5000",
            "--backend-store-uri", "sqlite:////mlflow/mlflow.db",
            "--artifacts-destination", "/mlflow/artifacts",
            "--serve-artifacts",
            "--workers", "2",
          ]

          port {
            name           = "http"
            container_port = 5000
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "512Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          # The first start creates the database schema, which takes longer.
          # /health can take over a second under load, so allow 5 seconds.
          startup_probe {
            http_get {
              path = "/health"
              port = "http"
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 36
          }

          readiness_probe {
            http_get {
              path = "/health"
              port = "http"
            }
            period_seconds  = 10
            timeout_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = "http"
            }
            period_seconds    = 20
            timeout_seconds   = 5
            failure_threshold = 3
          }

          volume_mount {
            name       = "data"
            mount_path = "/mlflow"
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.mlflow_artifacts.metadata[0].name
          }
        }
      }
    }
  }

  timeouts {
    create = "6m"
    update = "6m"
  }
}

# In-cluster address for pipeline steps and serving pods:
# http://mlflow.mlflow.svc.cluster.local:5000
resource "kubernetes_service_v1" "mlflow" {
  metadata {
    name      = "mlflow"
    namespace = kubernetes_namespace_v1.mlflow.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "mlflow"
    }
  }

  spec {
    type = "ClusterIP"
    selector = {
      "app.kubernetes.io/name" = "mlflow"
    }
    port {
      name        = "http"
      port        = 5000
      target_port = "http"
    }
  }
}

# In-cluster Python package cache. Every pipeline step installs its pinned
# packages at start-up; from PyPI that took minutes per step and broke runs
# when a download dropped. scripts/build_wheelhouse.sh downloads the wheels
# once and scripts/sync_wheelhouse.sh copies them onto this volume. Pipeline
# pods then install with --no-index from this server only.
resource "kubernetes_namespace_v1" "package_cache" {
  metadata {
    name = "package-cache"
    labels = {
      "app.kubernetes.io/part-of"          = "k8s-diabetes-prediction"
      "pod-security.kubernetes.io/enforce" = "baseline"
    }
  }

  depends_on = [terraform_data.minikube_cluster]
}

resource "kubernetes_persistent_volume_claim_v1" "wheelhouse" {
  metadata {
    name      = "wheelhouse"
    namespace = kubernetes_namespace_v1.package_cache.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "package-cache"
    }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "csi-hostpath-sc"
    resources {
      requests = {
        storage = var.package_cache_size
      }
    }
  }

  wait_until_bound = true

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "kubernetes_deployment_v1" "package_cache" {
  metadata {
    name      = "package-cache"
    namespace = kubernetes_namespace_v1.package_cache.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "package-cache"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "package-cache"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
          "app.kubernetes.io/name"    = "package-cache"
        }
      }

      spec {
        container {
          name              = "server"
          image             = var.package_cache_image
          image_pull_policy = "IfNotPresent"
          # A plain directory listing is a valid pip --find-links page.
          command = ["python", "-m", "http.server", "8000", "--directory", "/wheels"]

          port {
            name           = "http"
            container_port = 8000
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }

          readiness_probe {
            http_get {
              path = "/"
              port = "http"
            }
            period_seconds  = 10
            timeout_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/"
              port = "http"
            }
            period_seconds  = 30
            timeout_seconds = 5
          }

          volume_mount {
            name       = "wheels"
            mount_path = "/wheels"
          }
        }

        volume {
          name = "wheels"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.wheelhouse.metadata[0].name
          }
        }
      }
    }
  }

  timeouts {
    create = "6m"
    update = "6m"
  }
}

resource "kubernetes_service_v1" "package_cache" {
  metadata {
    name      = "package-cache"
    namespace = kubernetes_namespace_v1.package_cache.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
      "app.kubernetes.io/name"    = "package-cache"
    }
  }

  spec {
    type = "ClusterIP"
    selector = {
      "app.kubernetes.io/name" = "package-cache"
    }
    port {
      name        = "http"
      port        = 8000
      target_port = "http"
    }
  }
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

output "mlflow_tracking_uri" {
  description = "In-cluster MLflow address for pipeline steps and serving pods."
  value       = "http://${kubernetes_service_v1.mlflow.metadata[0].name}.${kubernetes_service_v1.mlflow.metadata[0].namespace}.svc.cluster.local:5000"
}

output "package_cache_url" {
  description = "pip --find-links URL for pipeline steps."
  value       = "http://${kubernetes_service_v1.package_cache.metadata[0].name}.${kubernetes_service_v1.package_cache.metadata[0].namespace}.svc.cluster.local:8000/"
}
