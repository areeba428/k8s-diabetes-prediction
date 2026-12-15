terraform {
  required_version = ">= 1.17.2, < 1.18.0"

  # State lives outside the repository so this checkout and Jenkins
  # workspaces share one state. The path is given at init:
  #   terraform init -backend-config="path=$HOME/.local/state/k8s-diabetes-prediction/terraform.tfstate"
  backend "local" {}

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }
}

# The Kubernetes provider reads the live API during plan, so the diabetes
# profile has to be running before `terraform plan`. minikube start in
# main.tf is what creates that profile; this block only selects it.
provider "kubernetes" {
  config_path    = pathexpand("~/.kube/config")
  config_context = var.minikube_profile
}
