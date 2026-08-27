# mlops-simplified-repo

<img alt="Python" src="https://img.shields.io/badge/python-3.13-blue.svg" /> </a>
<img alt="GitHub" src="https://img.shields.io/github/license/huggingface/transformers.svg?color=blue"> </a>
[![Ruff](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/astral-sh/ruff/main/assets/badge/v2.json)](https://github.com/astral-sh/ruff)
![Black](https://img.shields.io/badge/code%20style-black-000000.svg)


[black]: http://github.com/psf/black
[black-shield]: https://img.shields.io/badge/code%20style-black-black.svg?style=for-the-badge&labelColor=gray


![Visual Studio Code](https://img.shields.io/badge/Visual%20Studio%20Code-0078d7.svg?style=for-the-badge&logo=visual-studio-code&logoColor=white) ![Postgres](https://img.shields.io/badge/postgres-%23316192.svg?style=for-the-badge&logo=postgresql&logoColor=white)  ![Python](https://img.shields.io/badge/python-3670A0?style=for-the-badge&logo=python&logoColor=ffdd54) ![scikit-learn](https://img.shields.io/badge/scikit--learn-%23F7931E.svg?style=for-the-badge&logo=scikit-learn&logoColor=white) 

![Ubuntu](https://img.shields.io/badge/Ubuntu-E95420?style=for-the-badge&logo=ubuntu&logoColor=white) ![Docker](https://img.shields.io/badge/docker-%230db7ed.svg?style=for-the-badge&logo=docker&logoColor=white) ![Kubernetes](https://img.shields.io/badge/kubernetes-%23326ce5.svg?style=for-the-badge&logo=kubernetes&logoColor=white) ![Terraform](https://img.shields.io/badge/terraform-%235835CC.svg?style=for-the-badge&logo=terraform&logoColor=white) ![ArgoCD](https://img.shields.io/badge/argocd-%23EF7B4D.svg?style=for-the-badge&logo=argo&logoColor=white)

This repo is a simplified fork of [mlops-kubernetes](https://github.com/wmaucla/mlops-kubernetes): a fully self-contained, local kubernetes deployment of a MLops cycle. It showcases various ML tools and, more importantly, how they are managed. Run this end to end to get a glimpse into the true complexity of setting up a MLOps platform.

What's different from the parent repo:

- **No Seldon Core.** Model serving, versioning, and A/B/canary traffic splitting are done with plain Kubernetes `Deployment` + `Service` objects instead of a dedicated model-serving mesh.
- **Argo Workflows is the pipeline execution engine.** The data/model training pipeline (dataflow → modelflow) runs as a formalized Argo Workflow (`argo-workflows/pipeline-workflowtemplate.yaml`) instead of raw `kubectl apply` of Pod manifests.
- **ArgoCD is the (manual) deploy trigger.** `k8s/` -- the model-serving layer -- is GitOps-managed by ArgoCD, but deliberately **not** auto-synced: deploying a newly-trained model to serving is a separate, explicit action you take (see "Order of operations" below), not something that happens automatically the moment training finishes.

See [AGENT.md](AGENT.md) for a deeper breakdown of what changed and why, including a few non-obvious gotchas -- several of the fixes below were only found by actually running this end to end against a live cluster.

## 🚀 Features 🚀

1. Setting up a local k8s cluster via minikube
2. Deploying postgres DB as a datastore via terraform
3. Metaflow flows run as a formalized Argo Workflow (`argo submit`), not raw `kubectl apply`
4. Feast for feature store implementation
5. Mlflow for model registry
6. Native Kubernetes `Deployment`/`Service` for model serving (no Seldon, no service mesh)
7. ArgoCD for GitOps-managed, manually-triggered deployment of the serving layer

See a high level overview here:

![mlops_platform.png](mlops_platform.png)

Note that Kafka is not shown (yet) in this example.

## 📁 Repo layout 📁

```
.
├── app/               application code: metaflow flows, feast defs, the native inference server
├── tf/                terraform: postgres, minio, prometheus/grafana, argocd, argo-workflows
├── k8s/               steady-state serving manifests -- GitOps-managed by ArgoCD, manual sync only
├── jobs/archive/       ARCHIVED one-off metaflow pod manifests -- superseded by argo-workflows/
├── argocd/             ArgoCD Application definition (manual-sync-only)
├── argo-workflows/     the active Argo WorkflowTemplate (training only, no auto-deploy)
│   └── archive/         an earlier version that also auto-deployed -- kept for reference
├── ansible/            Ansible playbook, alternative to scripts/end_to_end_pipeline.sh
├── debugging/          throwaway debug pods
├── scripts/            end_to_end_pipeline.sh (full bootstrap), deploy.sh (infra-only setup)
└── icons/              diagram assets
```

## 🔨 Versions 🔨

* Minikube for k8s cluster setup
    * minikube v1.38.1
    * Kubernetes v1.37.0 (stable)
    * Helm v4.2.4 CLI (the terraform helm provider embeds its own SDK independent of this; a v3.x `helm` CLI works fine too if you hit issues with v4)

* Terraform for IaC
    * 1.16.0 (see `.tool-versions` -- `asdf install` picks this up automatically if you use asdf)

* K9s for ease of k8s management
    * v0.51.0

* Argo
    * argo-cd chart 10.4.0 (ArgoCD v3.5.1)
    * argo-workflows chart 2.0.2 (Argo Workflows v4.1.2)


## 💻 Order of operations 💻

### The fast path

`scripts/end_to_end_pipeline.sh` is purely self-contained -- it runs the whole thing, no separate terminals or manual steps required. It tears down/recreates minikube, applies terraform, patches the postgres IP/password into `feature_store.yaml`, builds the image, submits the training pipeline as an Argo Workflow and waits for it to genuinely finish, sets up `argocd` CLI access itself (port-forward + login), triggers the ArgoCD deploy (`argocd app sync mlops-model-serving --local ./k8s`), and then waits for `model-server` to actually become available and samples it. The polling interval in that last wait tightens over time -- 60s for the first 3 minutes, 30s for the next 2, then 10s -- as a safety net in case the rollout is slow, though the sync itself is normally near-instant. Run it from the repo root:

Every run genuinely wipes and rebuilds the cluster from scratch: `minikube delete` destroys everything (postgres/minio data included, none of it is meant to persist across runs), and the script also deletes terraform's own local state file -- terraform state is a file on this machine, not inside the cluster, so it survives `minikube delete` on its own and would otherwise make `terraform apply` compare against stale references to resources that no longer exist anywhere.

```bash
./scripts/end_to_end_pipeline.sh
```

If the infra is already up and you just want to (re)run terraform, `scripts/deploy.sh` does infra-setup only (postgres, minio, monitoring, ArgoCD, Argo Workflows) -- no image build, no pipeline, no deploy.

The rest of this section is the full sequence broken out, for when you want to run/debug it a step at a time.

1. **Start minikube**

```bash
sudo dockerd        # if docker isn't already running
minikube start --cpus=4 --memory=16384
```

2. **Stand up the infra with terraform** (postgres, minio, prometheus/grafana, ArgoCD, Argo Workflows)

```bash
export KUBE_CONFIG_PATH=~/.kube/config
terraform -chdir=tf init
terraform -chdir=tf apply
```

This takes a while -- it's installing five helm releases plus the ArgoCD `Application` and the Argo `WorkflowTemplate`.

3. **Patch in the postgres connection info**

Postgres doesn't have a stable in-cluster DNS name wired up in this demo (see [AGENT.md](AGENT.md)), so its pod IP and password need to be patched into `app/feast/feature_store.yaml` by hand (or let `end_to_end_pipeline.sh` do it with `sed`):

```bash
kubectl get pod psql-postgresql-0 -o jsonpath='{.status.podIP}'
kubectl get secret --namespace default psql-postgresql -o jsonpath="{.data.postgres-password}" | base64 -d
```

4. **Build the pipeline image inside minikube's docker daemon**

```bash
eval $(minikube docker-env)
docker build -t pipeline .
```

5. **Run the training pipeline** (dataflow: loads iris into postgres, applies the feast feature view; modelflow: trains, registers with mlflow, uploads `iris-model.pkl` to minio) as a formalized Argo Workflow:

```bash
argo submit --watch -n argo --from workflowtemplate/mlops-pipeline \
  -p postgres-host=<PSQL_POD_IP> -p postgres-password=<POSTGRES_PASSWORD>
```

`argo-workflows/pipeline-workflowtemplate.yaml` (already applied to the cluster by terraform in step 2) encodes this as a `dataflow -> modelflow` DAG. `--watch` streams step-by-step status and exits non-zero on failure. For quick one-off manual debugging without the full Argo Workflows machinery, the raw Pod manifests these steps used to run as are still around at `jobs/archive/*.yaml` (`kubectl apply -f jobs/archive/metaflow_dataflow_pod.yaml`), but they're not applied by any script.

6. **Deploy the model.** `k8s/` is GitOps-managed by ArgoCD (`argocd/application.yaml`, applied in step 2). ArgoCD's own `syncPolicy` has no `automated:` block -- it never reconciles on its own schedule, which matters because that could otherwise race a model that isn't trained yet. `scripts/end_to_end_pipeline.sh` runs this command itself, right after step 5's training genuinely finishes (so there's no race to worry about), but if you're doing this step by step, run it yourself once training is done:

```bash
argocd app sync mlops-model-serving --local ./k8s
```

This is **fully local**: `--local` renders the manifests from files on whatever machine runs the `argocd` CLI and pushes them directly -- no git query happens at all (confirmed live: this deploys straight from an uncommitted working tree). It needs the `argocd` CLI logged in first -- see "Poking at ArgoCD" below (or just use `end_to_end_pipeline.sh`, which sets this up for you automatically).

If you'd rather use real GitOps (committed history, not the working tree) -- e.g. once you've actually pushed to a remote and want `syncPolicy.automated` to mean something -- that still works too:

```bash
git add k8s/ && git commit -m "deploy model" && git push
kubectl patch application mlops-model-serving -n argocd --type merge -p '{"operation":{"sync":{}}}'
# or: argocd app sync mlops-model-serving   (without --local)
```

Check status with `kubectl get application mlops-model-serving -n argocd`, or `kubectl get application mlops-model-serving -n argocd -o jsonpath='{.status.operationState.message}'` for the detailed sync result.

7. **Sample the model**

```bash
kubectl port-forward svc/model-service 8080:80
curl http://localhost:8080/predict \
   -H "Content-Type: application/json" \
   -d '{"data": [[1, 2, 3, 4]]}'
```

8. **(Optional) Deploy a challenger for A/B testing**

```bash
argocd app sync mlops-model-serving --local ./k8s
```

`model-service` selects pods from both deployments, so kube-proxy load-balances across whichever replicas are running -- the split is controlled purely by replica count (2/2 by default = 50/50; `kubectl scale deployment/model-server --replicas=3` gets you ~75/25).

**`kubectl port-forward` pins to a single pod and will never show the split.** To actually observe it, generate traffic from inside the cluster:

```bash
kubectl run sample-requests --image=pipeline --image-pull-policy=Never --restart=Never \
  --command -- python app/sample_requests.py
kubectl logs -f sample-requests
# Counter({'challenger': 32, 'base': 28}) example simulation of 60 requests
kubectl delete pod sample-requests
```

### Poking at ArgoCD / Argo Workflows directly

```bash
# ArgoCD UI (user: admin)
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
kubectl port-forward svc/argocd-server -n argocd 8443:443
# open https://localhost:8443

# Argo Workflows UI
kubectl port-forward svc/argo-workflows-server -n argo 2746:2746
# open https://localhost:2746 -- depending on the chart's auth-mode default you may need a
# token from `argo auth token`

# argocd CLI login, if you'd rather use `argocd app sync` than the kubectl-patch trick above
brew install argocd   # or see https://argo-cd.readthedocs.io/en/stable/cli_installation/
kubectl port-forward svc/argocd-server -n argocd 8443:443 &
argocd login localhost:8443 --username admin \
  --password "$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)" \
  --insecure
```

### Ansible (alternative to scripts/end_to_end_pipeline.sh)

`ansible/playbook.yml` runs the *older* end-to-end sequence -- minikube reset, terraform, postgres connection lookup, image build, data/model pipeline, model deploy, sample request, all in one pass -- using `kubernetes.core` modules and Jinja templating instead of raw `kubectl`/`sed`. It predates the Argo Workflows formalization and the training/deploy decoupling above: it still applies the dataflow/modelflow steps as plain Pods (not an Argo Workflow) and still auto-deploys+samples the model at the end, rather than stopping for a manual ArgoCD sync. It's kept alongside the shell script as a distinct, self-contained alternative rather than kept in lockstep with it; use whichever fits your workflow.

Install (either path works; Ansible itself needs a real Python, not just a `pip install` in some setups):

```bash
brew install ansible          # macOS
# or
pip install --user ansible    # anywhere with Python
```

Then install the two collections it depends on and the `kubernetes` Python client the `kubernetes.core` modules need to talk to the API:

```bash
ansible-galaxy collection install -r ansible/requirements.yml
pip install --user kubernetes
```

Run it:

```bash
ansible-playbook ansible/playbook.yml
```

The minikube reset (delete + start) is destructive to any cluster you already have up -- skip it if you want to keep what's running and just re-run the rest:

```bash
ansible-playbook ansible/playbook.yml --skip-tags reset
```

Same `docker`/minikube API version caveat as everywhere else in this README applies to the image-build task; pass `-e docker_api_version=<version>` if you hit it (see [AGENT.md](AGENT.md)).

### Manual installations

This is only necessary if testing this out manually. The following notes are only kept from the development cycle:

#### Installing postgres

Helpful tips for postgres:

```
psql -h 10.244.0.11 -U postgres -d postgres -p 5432  # for connecting to the pod containing postgres
DROP DATABASE mydb; # for deleting db
```

In order to view password for postgres:

```
kubectl get secret --namespace default psql-postgresql -o jsonpath="{.data.postgres-password}" | base64 -d
```

Other, helpful commands:
```
kubectl port-forward --namespace default svc/psql-postgresql 5432:5432 &
    PGPASSWORD="$POSTGRES_PASSWORD" psql --host 127.0.0.1 -U postgres -d postgres -p 5432
```

#### Testing Jobs
For testing purposes an on iterations:

```bash
docker build -t pipeline . && kubectl delete -f jobs/archive/metaflow_modelflow_pod.yaml && kubectl apply -f jobs/archive/metaflow_modelflow_pod.yaml
```
