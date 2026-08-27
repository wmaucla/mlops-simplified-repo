#!/bin/bash
# Infrastructure-only setup: brings up everything terraform manages (postgres, minio,
# prometheus/grafana, ArgoCD, Argo Workflows) against whatever cluster the current kube context
# points at. Does not touch the pipeline image, the metaflow pipeline, or the model-serving
# manifests -- see scripts/end_to_end_pipeline.sh for the full flow including those.
#
# Usage:
#   ./scripts/deploy.sh

set -euo pipefail

# Always operate relative to the repo root, regardless of where this is invoked from.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Verify required tools are on PATH before doing anything -- see end_to_end_pipeline.sh for why
# `command -v` rather than checking for a specific install method.
REQUIRED_TOOLS=(minikube terraform kubectl)
MISSING_TOOLS=()
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    MISSING_TOOLS+=("$tool")
  fi
done
if [ ${#MISSING_TOOLS[@]} -gt 0 ]; then
  echo "Missing required tool(s): ${MISSING_TOOLS[*]}" >&2
  exit 1
fi

echo "Target context: $(kubectl config current-context)"

# ArgoCD is a local install (see AGENT.md): it reads this repo via a minikube mount, not a git
# remote. That mount has to be a real, separately-managed process the user keeps running -- it
# can't be reliably started here (see AGENT.md for why that was tried and reliably failed).
if ! pgrep -f "minikube mount" > /dev/null; then
  echo "minikube mount is not running. Start it in its own terminal first:" >&2
  echo "  minikube mount \"\$(pwd):/mnt/mlops-simplified-repo\"" >&2
  exit 1
fi

echo "--- Applying terraform (postgres, minio, monitoring, ArgoCD, Argo Workflows) ---"
terraform -chdir=tf init
terraform -chdir=tf apply -auto-approve

echo
echo "--- Waiting for postgres to be ready ---"
kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=120s

echo
echo "Infrastructure is up. Next steps:"
echo "  - Run the metaflow pipeline: see scripts/end_to_end_pipeline.sh, or submit it directly via"
echo "    Argo Workflows (argo submit -n argo --from workflowtemplate/mlops-pipeline ...)"
echo "  - ArgoCD UI: kubectl port-forward svc/argocd-server -n argocd 8443:443"
echo "  - Argo Workflows UI: kubectl port-forward svc/argo-workflows-server -n argo 2746:2746"
