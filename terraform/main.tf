# Phase 1 creates the cluster, the namespaces, and the artifact volume.
# Phase 3 adds the MLflow tracking server and registry.
# Phase 4 adds the in-cluster Python package cache for the pipeline steps.
# Phase 6 adds the model servers (3 replicas) and the NGINX load balancer.
# Phase 8 adds the HTML frontend, served by the same NGINX.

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

# Model servers: mlflow models serve loads the champion model from the
# registry at start-up. The MLflow 2.22.1 image already has the packages the
# model was trained with, so --env-manager local installs nothing.
locals {
  model_labels = {
    "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
    "app.kubernetes.io/name"    = "diabetes-model"
  }
  nginx_labels = {
    "app.kubernetes.io/part-of" = "k8s-diabetes-prediction"
    "app.kubernetes.io/name"    = "nginx-lb"
  }
}

resource "kubernetes_deployment_v1" "model" {
  metadata {
    name      = "diabetes-model"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.model_labels
    annotations = {
      "diabetes-prediction/model-uri" = var.model_uri
    }
  }

  spec {
    replicas = var.model_replicas
    # A node pulling the 270 MB image over a slow link needs more than the
    # default 10 minutes; at that default Kubernetes marks the rollout failed.
    progress_deadline_seconds = 3600

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "diabetes-model"
      }
    }

    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = "0"
        max_surge       = "1"
      }
    }

    template {
      metadata {
        labels = local.model_labels
      }

      spec {
        node_selector = var.model_node == "" ? {} : {
          "kubernetes.io/hostname" = var.model_node
        }

        # Spread the replicas over the nodes they may use.
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = {
              "app.kubernetes.io/name" = "diabetes-model"
            }
          }
        }

        container {
          name              = "model"
          image             = var.model_serving_image
          image_pull_policy = "IfNotPresent"
          command = [
            "mlflow", "models", "serve",
            "--model-uri", var.model_uri,
            "--env-manager", "local",
            "--host", "0.0.0.0",
            "--port", "8080",
            "--workers", "1",
          ]

          env {
            name  = "MLFLOW_TRACKING_URI"
            value = "http://${kubernetes_service_v1.mlflow.metadata[0].name}.${kubernetes_service_v1.mlflow.metadata[0].namespace}.svc.cluster.local:5000"
          }

          port {
            name           = "http"
            container_port = 8080
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "384Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          # Start-up downloads the model from MLflow and loads it.
          startup_probe {
            http_get {
              path = "/ping"
              port = "http"
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 60
          }

          readiness_probe {
            http_get {
              path = "/ping"
              port = "http"
            }
            period_seconds  = 10
            timeout_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/ping"
              port = "http"
            }
            period_seconds    = 20
            timeout_seconds   = 5
            failure_threshold = 3
          }
        }
      }
    }
  }

  # A node may still be pulling the 270 MB image over a slow link.
  timeouts {
    create = "60m"
    update = "60m"
  }
}

# Headless: DNS returns every ready model pod, so NGINX balances across pods
# itself instead of going through one ClusterIP.
resource "kubernetes_service_v1" "model_pods" {
  metadata {
    name      = "diabetes-model-pods"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.model_labels
  }

  spec {
    cluster_ip = "None"
    selector = {
      "app.kubernetes.io/name" = "diabetes-model"
    }
    port {
      name        = "http"
      port        = 8080
      target_port = "http"
    }
  }
}

resource "kubernetes_config_map_v1" "nginx" {
  metadata {
    name      = "nginx-lb"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.nginx_labels
  }

  data = {
    "default.conf" = <<-EOT
      # Re-resolve the headless Service every 5 s, so new or restarted model
      # pods join the pool. 'resolve' needs NGINX 1.27.3+ and a shared zone.
      resolver kube-dns.kube-system.svc.cluster.local valid=5s ipv6=off;

      upstream diabetes_model {
        zone diabetes_model 64k;
        server ${kubernetes_service_v1.model_pods.metadata[0].name}.${kubernetes_namespace_v1.serving.metadata[0].name}.svc.cluster.local:8080 resolve;
      }

      log_format upstream '$remote_addr "$request" $status upstream=$upstream_addr time=$upstream_response_time';
      access_log /dev/stdout upstream;

      server {
        listen 8080;

        location = /healthz {
          access_log off;
          return 200 "ok\n";
        }

        # The frontend (frontend/index.html) at /.
        location / {
          root /usr/share/nginx/html;
          try_files $uri /index.html;
          add_header Cache-Control "no-store";
        }

        # The model servers' API, round-robin across the pods.
        location ~ ^/(invocations|ping|health|version)$ {
          proxy_pass http://diabetes_model;
          proxy_next_upstream error timeout http_502 http_503;
          proxy_read_timeout 30s;
          # Which model pod answered: proof of load balancing.
          add_header X-Served-By $upstream_addr always;
        }
      }
    EOT
  }
}

# The frontend page, from frontend/index.html in this repository.
resource "kubernetes_config_map_v1" "frontend" {
  metadata {
    name      = "frontend"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.nginx_labels
  }

  data = {
    "index.html" = file("${path.module}/../frontend/index.html")
  }
}

resource "kubernetes_deployment_v1" "nginx" {
  metadata {
    name      = "nginx-lb"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.nginx_labels
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "nginx-lb"
      }
    }

    template {
      metadata {
        labels = local.nginx_labels
        annotations = {
          # Restart NGINX when its configuration or the frontend changes.
          "diabetes-prediction/config-sha"   = sha256(kubernetes_config_map_v1.nginx.data["default.conf"])
          "diabetes-prediction/frontend-sha" = sha256(kubernetes_config_map_v1.frontend.data["index.html"])
        }
      }

      spec {
        container {
          name              = "nginx"
          image             = var.nginx_image
          image_pull_policy = "IfNotPresent"

          port {
            name           = "http"
            container_port = 8080
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "32Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "128Mi"
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds = 20
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }

          volume_mount {
            name       = "frontend"
            mount_path = "/usr/share/nginx/html"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.nginx.metadata[0].name
          }
        }

        volume {
          name = "frontend"
          config_map {
            name = kubernetes_config_map_v1.frontend.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "nginx" {
  metadata {
    name      = "nginx-lb"
    namespace = kubernetes_namespace_v1.serving.metadata[0].name
    labels    = local.nginx_labels
  }

  spec {
    type = "ClusterIP"
    selector = {
      "app.kubernetes.io/name" = "nginx-lb"
    }
    port {
      name        = "http"
      port        = 80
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

output "frontend_url" {
  description = "Frontend through NGINX, after: kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80"
  value       = "http://localhost:8088/"
}

output "prediction_endpoint" {
  description = "Model API through NGINX. From the host: kubectl --context diabetes -n serving port-forward svc/nginx-lb 8088:80, then POST http://localhost:8088/invocations."
  value       = "http://${kubernetes_service_v1.nginx.metadata[0].name}.${kubernetes_service_v1.nginx.metadata[0].namespace}.svc.cluster.local/invocations"
}
