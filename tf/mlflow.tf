resource "null_resource" "apply_mlflow_yaml" {
  # Always re-run (kubectl apply is idempotent) -- same rationale as null_resource.apply_minio_yaml
  # in tf/minio.tf: a file-hash trigger wouldn't detect a `minikube delete && minikube start` cycle
  # wiping the cluster out from under terraform's state.
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    command = "kubectl apply -f ${path.module}/../k8s/mlflow.yaml"
  }
}
