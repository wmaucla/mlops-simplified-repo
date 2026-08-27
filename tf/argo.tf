# Deploying is done via `argocd app sync mlops-model-serving --local ./k8s` (see README/AGENT.md),
# which renders manifests from local files on whatever machine runs the `argocd` CLI and pushes
# them directly -- no git query happens at all for that operation, confirmed live. That means this
# release doesn't need anything special wired up for ArgoCD to reach this repo's working directory:
# no minikube mount, no hostPath volume into the repo-server pod, no git safe.directory workaround.
# An earlier version of this file did all of that (bridging the repo in via `minikube mount` + a
# repoServer hostPath volume, so argocd/application.yaml's repoURL could point at a `file://` path
# and support normal git-history-based syncs without needing a push). It worked, but `--local` is a
# better fit for "fully local, no race condition, no git required at all" and needs none of that
# machinery's fragility (see AGENT.md's "terraform state survives minikube delete" section for what
# the mount-based approach cost to get working, and why it was still worth abandoning anyway).
resource "helm_release" "argo_cd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.4.0"
  namespace        = "argocd"
  create_namespace = true
  wait             = true
  timeout          = 900
}

resource "helm_release" "argo_workflows" {
  name             = "argo-workflows"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-workflows"
  version          = "2.0.2"
  namespace        = "argo"
  create_namespace = true
  wait             = true
  timeout          = 900

  # Have the chart actually create the "argo-workflow" service account (it only wires up RBAC for
  # it by default, without creating it) -- pipeline-workflowtemplate.yaml runs as that SA. The
  # pipeline is training-only (see AGENT.md -- deploying is a separate, manual ArgoCD step), so
  # dataflow/modelflow don't touch the k8s API at all and this SA needs no extra permissions beyond
  # what the chart already wires up for running pods in "argo".
  set = [
    {
      name  = "workflow.serviceAccount.create"
      value = "true"
    },
    {
      # crds.full=true (the chart default) installs the complete OpenAPI-schema CRDs via a
      # pre-install hook Job that server-side-applies them; on several k8s API server versions
      # (confirmed on v1.28.3) that install fails outright with "estimated rule cost total for
      # entire OpenAPIv3 schema exceeds budget" -- the CRDs' x-kubernetes-validations (CEL) rules
      # on the artifacts fields are too expensive for the API server's CEL cost budget. This is a
      # known upstream argo-workflows/argo-helm issue, not fixable by picking a different chart
      # version (2.0.2 is already the newest, and older versions ship the same oversized schema).
      # crds.full=false installs minified CRDs (x-kubernetes-preserve-unknown-fields) instead,
      # which sidesteps the budget entirely at the cost of losing CRD-level schema validation.
      name  = "crds.full"
      value = "false"
    }
  ]
}

# The Application/WorkflowTemplate CRDs only exist once the respective helm releases are up,
# so apply them the same way minio.yaml is applied: a triggered local kubectl apply. Always
# re-run (see the comment on null_resource.apply_minio_yaml in tf/minio.tf) rather than triggering
# off the file hash -- otherwise a `minikube delete && minikube start` cycle leaves these objects
# permanently missing from the fresh cluster, since terraform has no way to detect that a
# null_resource's kubectl-applied objects vanished along with the old cluster.
resource "null_resource" "apply_argocd_application" {
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    command = "kubectl apply -f ${path.module}/../argocd/application.yaml"
  }

  depends_on = [helm_release.argo_cd]
}

resource "null_resource" "apply_argo_workflows_pipeline" {
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    command = "kubectl apply -f ${path.module}/../argo-workflows/pipeline-workflowtemplate.yaml && kubectl apply -f ${path.module}/../argo-workflows/ui-rbac.yaml"
  }

  depends_on = [helm_release.argo_workflows]
}
