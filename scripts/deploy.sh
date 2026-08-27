#!/bin/bash
# Infra + image bootstrap: starts minikube (if not already running), applies everything terraform
# manages (postgres, minio, mlflow, prometheus/grafana, ArgoCD, Argo Workflows), patches the live
# postgres connection info into feature_store.yaml, and builds the pipeline + mlflow-server images --
# i.e. everything needed right up to submitting the training pipeline as an Argo Workflow, but stops
# there and prints the command to do that yourself. Unlike scripts/end_to_end_pipeline.sh, this
# does NOT delete/reset an existing cluster -- it's meant to be safe to (re-)run against a cluster
# you want to keep. See scripts/end_to_end_pipeline.sh for the full flow including training and
# deploy, or ansible/playbook.yml for the same end state via Ansible instead.
#
# Usage:
#   ./scripts/deploy.sh

set -euo pipefail

# Always operate relative to the repo root, regardless of where this is invoked from.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Step 0: Verify all tools this script shells out to are actually on PATH. `command -v` checks
# PATH directly, so this doesn't care how each tool got installed (Homebrew, apt, manual download,
# asdf, ...) -- only that it's there.
REQUIRED_TOOLS=(minikube terraform kubectl docker sed grep curl base64)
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
      sed|grep|curl|base64)
        echo "  $tool normally ships with the OS -- check your PATH before reinstalling it" >&2 ;;
      *) echo "  $tool: no install hint available, check your package manager" >&2 ;;
    esac
  done
  exit 1
fi

echo "All required tools found on PATH: ${REQUIRED_TOOLS[*]}"

# Step 1: Start minikube if it isn't already running. Idempotent, unlike
# end_to_end_pipeline.sh's `minikube delete && minikube start` -- this is meant to be safe to
# re-run against a cluster you already have up.
if ! minikube status > /dev/null 2>&1; then
  minikube start --cpus=4 --memory=16384
else
  echo "minikube is already running."
fi

# Step 2: Apply terraform (postgres, minio, monitoring, ArgoCD, Argo Workflows). No terraform
# state wipe here (unlike end_to_end_pipeline.sh) -- that's only needed after a `minikube delete`,
# which this script never does; helm_release resources self-heal via drift detection either way,
# and the null_resource kubectl-apply resources always re-run regardless (see AGENT.md).
echo
echo "--- Applying terraform (postgres, minio, monitoring, ArgoCD, Argo Workflows) ---"
terraform -chdir=tf init
terraform -chdir=tf apply -auto-approve

# Step 3: Wait for postgres to be ready
echo
echo "--- Waiting for postgres to be ready ---"
kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=postgresql --timeout=120s

# Step 4: Ensure minio.yaml is applied (check via kubectl)
if ! kubectl get pods | grep -q "minio-deployment.*Running"; then
  echo "Minio pod not found or not running. Applying k8s/minio.yaml manually..."
  kubectl apply -f k8s/minio.yaml
else
  echo "Minio pod is already running."
fi

echo "Waiting for minio deployment to be available..."
kubectl wait --for=condition=available deployment/minio-deployment --timeout=120s

# Step 5: Get the internal IP of the psql-postgresql-0 pod and patch it into feature_store.yaml.
# Postgres doesn't have a stable in-cluster DNS name wired up in this demo (see AGENT.md).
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

sed -i "s/^\(\s*host:\s*\).*/\1$PSQL_POD_IP/" app/feast/feature_store.yaml
sed -i "s|^\(\s*path: postgresql://postgres:[^@]*@\)[^:]*|\1$PSQL_POD_IP|" app/feast/feature_store.yaml
sed -i "12s/.*/    password: $POSTGRES_PASSWORD/" app/feast/feature_store.yaml
sed -i "s|\(path: postgresql://postgres:\)[^@]*\(@.*\)|\1$POSTGRES_PASSWORD\2|" app/feast/feature_store.yaml

# Step 6: Build the pipeline image and the mlflow tracking-server image, both inside minikube's
# docker daemon. mlflow-deployment (applied by terraform in Step 2) can't actually start until the
# mlflow-server image exists -- it'll sit in ImagePullBackOff until this step builds it.
echo
echo "--- Building pipeline image inside minikube's docker daemon ---"
eval $(minikube docker-env)
if ! docker build -t pipeline .; then
  echo "Docker build failed. Exiting." >&2
  exit 1
fi

echo
echo "--- Building mlflow-server image inside minikube's docker daemon ---"
if ! docker build -t mlflow-server ./mlflow; then
  echo "mlflow-server image build failed. Exiting." >&2
  exit 1
fi

echo
echo "--- Waiting for the mlflow tracking server to become available ---"
kubectl wait --for=condition=available deployment/mlflow-deployment --timeout=120s

echo
echo "===================================================================="
echo "Infra and pipeline image are ready. Launch training with:"
echo "  argo submit --watch -n argo --from workflowtemplate/mlops-pipeline \\"
echo "    -p postgres-host=$PSQL_POD_IP -p postgres-password=$POSTGRES_PASSWORD"
echo
echo "(or run scripts/end_to_end_pipeline.sh instead, which does that and the ArgoCD deploy after)"
echo
echo "Other useful access points:"
echo "  Argo Workflows UI (do these in order -- the port-forward has to be up before login):"
echo "    1. kubectl port-forward svc/argo-workflows-server -n argo 2746:2746"
echo "       then open http://localhost:2746 (plain http, not https)"
echo "    2. Mint a bearer token and copy it pre-prefixed with 'Bearer ' straight to your"
echo "       clipboard (expires in 1h, so mint fresh right before logging in):"
echo '         printf '"'"'Bearer %s'"'"' "$(kubectl create token argo-workflow -n argo)" | xclip -selection clipboard'
echo "       (swap xclip -selection clipboard for pbcopy on macOS, wl-copy on Wayland)"
echo "       Paste it into the login field including the 'Bearer ' prefix."
echo "    3. Workflow Templates -> mlops-pipeline -> Submit. The form pre-fills postgres-host"
echo "       with a placeholder that fails fast on purpose -- overwrite it with the real value"
echo "       ($PSQL_POD_IP) before hitting Submit."
echo
echo "  ArgoCD UI (do these in order -- the port-forward has to be up before login):"
echo "    1. kubectl port-forward svc/argocd-server -n argocd 8443:443"
echo "       then open https://localhost:8443 -- note https, not http: ArgoCD *does* terminate"
echo "       TLS on this port (unlike the Argo Workflows UI above). It's a self-signed cert, so"
echo "       click through your browser's warning (Advanced -> Proceed)."
echo "    2. Username admin, password:"
echo "         kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
echo
echo "  MLflow UI (tracked runs/registered models from training -- no login required):"
echo "    kubectl port-forward svc/mlflow 5001:5000"
echo "    then open http://localhost:5001"
echo "===================================================================="
