terraform {
  required_version = "~>1.16"

  required_providers {
    helm = "~>3.2"
    null = "~>3.3"
  }
}

provider "helm" {
  kubernetes = {
    config_path    = "~/.kube/config"
    config_context = "minikube"
  }
}
