resource "null_resource" "apply_minio_yaml" {
  # Always re-run (kubectl apply is idempotent) rather than triggering off the file hash. A file
  # hash doesn't change across a `minikube delete && minikube start` cycle, but the cluster is
  # empty again -- a hash-only trigger would make terraform skip re-applying this on a fresh
  # cluster, since terraform's state has no way to detect that the *cluster* was wiped out from
  # under it (unlike helm_release, which terraform can query and see is genuinely gone).
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    command = "kubectl apply -f ${path.module}/../k8s/minio.yaml"
  }
}
