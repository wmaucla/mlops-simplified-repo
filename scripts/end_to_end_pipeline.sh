#!/bin/bash
# Full from-scratch bootstrap: minikube, terraform (postgres/minio/mlflow/monitoring/ArgoCD/Argo
# Workflows), postgres connection patching, image build (pipeline + mlflow-server), and the
# training pipeline (dataflow + modelflow), submitted as a formalized Argo Workflow rather than raw
# `kubectl apply` of Pod manifests (see argo-workflows/pipeline-workflowtemplate.yaml). Training runs
# are tracked in mlflow (see AGENT.md for UI access). Deploying the trained model to serving is a
# deliberately separate, manual step -- see the ArgoCD instructions this script prints at the end,
# and AGENT.md for why.

# Always operate relative to the repo root, regardless of where this is invoked from.
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

# Step 0: Verify all tools this script shells out to are actually on PATH. `command -v` checks
# PATH directly, so this doesn't care how each tool got installed (Homebrew, apt, manual download,
# asdf, ...) -- only that it's there.
REQUIRED_TOOLS=(minikube terraform kubectl docker sed grep curl base64 argo argocd)
MISSING_TOOLS=()

for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    MISSING_TOOLS+=("$tool")
  fi
done

if [ ${#MISSING_TOOLS[@]} -gt 0 ]; then
  echo "Missing required tool(s): ${MISSING_TOOLS[*]}" >&2
  echo "Install whichever way you prefer; Homebrew equivalents:" >&2
  for tool in "${MISSING_TOOLS[@]}"; do
    case "$tool" in
      minikube)  echo "  brew install minikube" >&2 ;;
      terraform) echo "  brew install terraform" >&2 ;;
      kubectl)   echo "  brew install kubectl" >&2 ;;
      docker)    echo "  brew install --cask docker   # needs a running daemon too, not just the CLI" >&2 ;;
      argo)      echo "  brew install argo" >&2 ;;
      argocd)    echo "  brew install argocd" >&2 ;;
      sed|grep|curl|base64)
        echo "  $tool normally ships with the OS -- check your PATH before reinstalling it" >&2 ;;
      *) echo "  $tool: no install hint available, check your package manager" >&2 ;;
    esac
  done
  exit 1
fi

echo "All required tools found on PATH: ${REQUIRED_TOOLS[*]}"

# Background port-forwards get tracked here and killed together on exit, however the script ends.
BACKGROUND_PIDS=()
cleanup_background_pids() {
  local pid
  for pid in "${BACKGROUND_PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
}
trap cleanup_background_pids EXIT

# Step 1: Wipe the cluster and rebuild from scratch.
minikube delete  # only delete if already exists
minikube start --cpus=4 --memory=16384

# Step 1a: Wipe terraform's own local state too. It's a file on this machine, not inside the
# cluster, so it survives `minikube delete` -- if left alone, terraform would compare its plan
# against stale state referring to resources that no longer exist anywhere. helm_release resources
# happen to self-heal via drift detection (terraform can query the cluster and see they're gone),
# but relying on that per-resource-type behavior isn't a guarantee, and null_resource has *no*
# drift detection at all (that's exactly the bug that made ArgoCD's Application and the
# WorkflowTemplate silently stay missing after a reset, before their triggers were fixed to always
# re-run). Deleting the state file removes any dependency on that working correctly: every run
# starts terraform with zero prior assumptions, matching the guaranteed-empty fresh cluster.
rm -rf tf/.terraform tf/terraform.tfstate tf/terraform.tfstate.backup

# Step 2: Initialize Terraform
terraform -chdir=tf init

# Step 3: Apply Terraform configuration
terraform -chdir=tf apply -auto-approve

# Step 4: Wait for psql-postgresql pod to be ready
kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=120s

# Step 5: Ensure minio.yaml is applied (check via kubectl)
if ! kubectl get pods | grep -q "minio-deployment.*Running"; then
  echo "Minio pod not found or not running. Applying k8s/minio.yaml manually..."
  kubectl apply -f k8s/minio.yaml
else
  echo "Minio pod is already running."
fi

echo "Waiting for minio deployment to be available..."
kubectl wait --for=condition=available deployment/minio-deployment --timeout=120s

# Step 6: Get the internal IP of the psql-postgresql-0 pod
PSQL_POD_IP=$(kubectl get pod psql-postgresql-0 -o jsonpath='{.status.podIP}')
echo "PostgreSQL Pod IP: $PSQL_POD_IP"

if [ -z "$PSQL_POD_IP" ]; then
  echo "Could not find internal IP for psql-postgresql-0 pod." >&2
  exit 1
fi

POSTGRES_PASSWORD=$(kubectl get secret --namespace default psql-postgresql -o jsonpath="{.data.postgres-password}" | base64 -d)
if [ -z "$POSTGRES_PASSWORD" ]; then
  echo "Could not fetch Postgres password from secret!" >&2
  exit 1
fi

# Step 6a: Update feast feature_store.yaml with the live connection info (the dataflow/modelflow
# steps read this file directly; it's baked into the pipeline image in step 7).
sed -i "s/^\(\s*host:\s*\).*/\1$PSQL_POD_IP/" app/feast/feature_store.yaml
sed -i "s|^\(\s*path: postgresql://postgres:[^@]*@\)[^:]*|\1$PSQL_POD_IP|" app/feast/feature_store.yaml
sed -i "12s/.*/    password: $POSTGRES_PASSWORD/" app/feast/feature_store.yaml
sed -i "s|\(path: postgresql://postgres:\)[^@]*\(@.*\)|\1$POSTGRES_PASSWORD\2|" app/feast/feature_store.yaml

# Step 7: Build the pipeline image and the mlflow tracking-server image, both inside minikube's
# docker daemon. mlflow-deployment (applied by terraform in Step 3) can't actually start until the
# mlflow-server image exists -- it'll sit in ImagePullBackOff until this step builds it.
eval $(minikube docker-env)
if ! docker build -t pipeline .; then
  echo "Docker build failed. Exiting." >&2
  exit 1
fi

if ! docker build -t mlflow-server ./mlflow; then
  echo "mlflow-server image build failed. Exiting." >&2
  exit 1
fi

echo "Waiting for the mlflow tracking server to become available..."
kubectl wait --for=condition=available deployment/mlflow-deployment --timeout=120s

# Step 8: Submit the training pipeline (dataflow -> modelflow) as an Argo Workflow and wait for it
# to finish. `--watch` streams status live, but its own exit code is NOT reliable for detecting a
# failed workflow -- confirmed live: `argo submit --watch` returns 0 even when the workflow's final
# phase is Failed. `--name` gives it a deterministic name so the actual phase can be checked
# directly via `kubectl get workflow` afterward, which does report it accurately.
WORKFLOW_NAME="mlops-pipeline-$(date +%s)"
echo "Submitting the mlops-pipeline Argo Workflow ($WORKFLOW_NAME)..."
argo submit --watch -n argo --from workflowtemplate/mlops-pipeline --name "$WORKFLOW_NAME" \
  -p postgres-host="$PSQL_POD_IP" -p postgres-password="$POSTGRES_PASSWORD"

WORKFLOW_PHASE=$(kubectl get workflow -n argo "$WORKFLOW_NAME" -o jsonpath='{.status.phase}')
if [ "$WORKFLOW_PHASE" != "Succeeded" ]; then
  echo "Argo Workflow finished with phase '$WORKFLOW_PHASE', not Succeeded. Exiting." >&2
  echo "Check logs with: kubectl logs -n argo -l workflows.argoproj.io/workflow=$WORKFLOW_NAME --all-containers" >&2
  exit 1
fi

# Step 9: Deploy the trained model to serving via ArgoCD. k8s/ is GitOps-managed
# (mlops-model-serving), with ArgoCD's own automated sync deliberately left off (see AGENT.md) --
# so this is the script explicitly triggering a one-shot sync, in order, right after training
# actually finished, rather than ArgoCD reconciling on its own schedule and potentially racing a
# model that isn't trained yet. That race is what mattered, not whether a human's hand is on the
# keyboard -- Step 8 already blocked until training genuinely completed, so it's safe to sync here.
echo
echo "Setting up ArgoCD CLI access..."
kubectl port-forward svc/argocd-server -n argocd 8443:443 > /tmp/end-to-end-argocd-pf.log 2>&1 &
BACKGROUND_PIDS+=("$!")

for _ in {1..15}; do
  if curl -sk -o /dev/null "https://localhost:8443/healthz"; then
    break
  fi
  sleep 1
done

ARGOCD_ADMIN_PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
if ! argocd login localhost:8443 --username admin --password "$ARGOCD_ADMIN_PASSWORD" --insecure > /dev/null 2>&1; then
  echo "Could not log the argocd CLI in -- deploying manually instead:" >&2
  echo "  argocd login localhost:8443 --username admin --password <see AGENT.md> --insecure" >&2
  echo "  argocd app sync mlops-model-serving --local ./k8s" >&2
  exit 1
fi

echo "Training pipeline complete. iris-model.pkl has been uploaded to minio."
echo "Deploying to serving now (argocd app sync mlops-model-serving --local ./k8s)..."
if ! argocd app sync mlops-model-serving --local ./k8s; then
  echo "Deploy failed. Retry it yourself once you've sorted out why:" >&2
  echo "  argocd app sync mlops-model-serving --local ./k8s" >&2
  echo "Check status with: kubectl get application mlops-model-serving -n argocd" >&2
  exit 1
fi

# Step 10: Wait for the rollout to actually become available, then sample it. The sync above
# usually only takes an instant, but the pod still needs to schedule, start, download the model
# from minio, and pass its readiness probe -- this polls for that instead of assuming it's
# instant. (Deploying manually instead -- e.g. `argocd app sync mlops-model-serving --local ./k8s`
# again after editing k8s/ -- still works and gets picked up here the same way.)
MODEL_WAIT_SECONDS=0
MODEL_WAIT_MAX_SECONDS=600
MODEL_READY=0

echo
echo "Waiting up to $((MODEL_WAIT_MAX_SECONDS / 60)) minutes for model-server to become available..."

while [ "$MODEL_WAIT_SECONDS" -lt "$MODEL_WAIT_MAX_SECONDS" ]; do
  if kubectl get deployment model-server -n default > /dev/null 2>&1 \
    && kubectl wait --for=condition=available deployment/model-server -n default --timeout=5s > /dev/null 2>&1; then
    MODEL_READY=1
    break
  fi

  # Reverse exponential backoff, phased by elapsed time rather than poll count: 60s intervals for
  # the first few minutes (plenty of time to react to the printed command and run it -- no point
  # checking often before that), 30s for the next couple of minutes, then 10s intervals timed to
  # land close to when a sync-then-rollout would realistically finish (sync is near-instant, but
  # the pod still needs to schedule, start, download the model, and pass its readiness probe).
  if [ "$MODEL_WAIT_SECONDS" -lt 180 ]; then
    POLL_INTERVAL=60
  elif [ "$MODEL_WAIT_SECONDS" -lt 300 ]; then
    POLL_INTERVAL=30
  else
    POLL_INTERVAL=10
  fi

  sleep "$POLL_INTERVAL"
  MODEL_WAIT_SECONDS=$((MODEL_WAIT_SECONDS + POLL_INTERVAL))
  echo "  ... still waiting (${MODEL_WAIT_SECONDS}s elapsed)"
done

if [ "$MODEL_READY" -eq 1 ]; then
  echo
  echo "model-server is available -- testing it now."
  kubectl port-forward svc/model-service -n default 8080:80 > /tmp/end-to-end-sample-pf.log 2>&1 &
  BACKGROUND_PIDS+=("$!")

  for _ in {1..10}; do
    if curl -s -o /dev/null "http://localhost:8080/healthz"; then
      break
    fi
    sleep 1
  done

  echo
  curl -s -X POST "http://localhost:8080/predict" \
    -H "Content-Type: application/json" \
    -d '{"data": [[1.0, 2.0, 3.0, 4.0]]}'
  echo
  echo
  echo "View this run in MLflow: kubectl port-forward svc/mlflow 5001:5000, then open http://localhost:5001"
else
  echo
  echo "Timed out after $((MODEL_WAIT_MAX_SECONDS / 60)) minutes waiting for model-server."
  echo "Deploy it with the sync command above, then test it with:"
  echo "  kubectl port-forward svc/model-service 8080:80 &"
  echo "  curl -X POST http://localhost:8080/predict -H 'Content-Type: application/json' -d '{\"data\": [[1.0, 2.0, 3.0, 4.0]]}'"
fi
