# AGENT.md

Notes for an AI agent (or new contributor) picking up this repo cold. For the detailed "how we got
here" narratives behind the facts below (bugs found, approaches tried and abandoned, what
live-verification actually involved), see [HISTORY.md](HISTORY.md).

## What this repo is

A fork of [mlops-kubernetes](https://github.com/wmaucla/mlops-kubernetes), simplified and re-architected:

1. **No Seldon Core.** Model serving/versioning/A-B-canary via plain Kubernetes `Deployment` +
   `Service`, not a model-serving mesh.
2. **Argo Workflows is the pipeline execution engine.** `argo-workflows/pipeline-workflowtemplate.yaml`
   runs dataflow -> modelflow as a real Argo Workflow, not raw `kubectl apply` of Pod manifests. It
   trains only -- deploying is a separate step, sequenced right after (see below).
3. **ArgoCD deploys `k8s/`**, via `argocd app sync mlops-model-serving --local ./k8s` -- fully local, no
   git commit or push required. `scripts/end_to_end_pipeline.sh` sets up ArgoCD CLI access and runs this
   sync itself, right after training finishes.
4. **Ansible (`ansible/playbook.yml`) is a second automation option**, kept in lockstep with the shell
   scripts via tags -- see "Ansible" below.
5. **The Argo Workflows web UI needs its own RBAC** (`argo-workflows/ui-rbac.yaml`), separate from what
   `argo submit` (CLI) needs -- see "Argo Workflows UI access" below.

## Repo layout

- `k8s/` -- steady-state serving manifests. ArgoCD `Application`'s sync `path`
  (`argocd/application.yaml`); sync is manual-only (no `automated:` in `syncPolicy`).
- `jobs/archive/` -- old one-off metaflow Pod manifests, superseded by Argo Workflows. Not applied by
  anything; kept for quick manual debugging only.
- `debugging/` -- throwaway debug pods, not applied by anything.
- `tf/` -- all terraform. Run via `terraform -chdir=tf ...`.
- `argocd/` -- the ArgoCD `Application` definition.
- `argo-workflows/` -- the active `WorkflowTemplate` + `ui-rbac.yaml` (grants the `argo-workflow`
  ServiceAccount UI browse/submit access). `argo-workflows/archive/` holds an earlier
  auto-deploying version of the template, kept for reference only -- not applied by anything.
- `scripts/` -- `end_to_end_pipeline.sh` (full from-scratch: minikube reset, terraform, image build,
  train, deploy, sample) and `deploy.sh` (same scope minus reset/train/deploy -- stops after image
  build). Both `cd` to the repo root themselves -- invoke as `./scripts/whatever.sh` from anywhere.
- `ansible/` -- `playbook.yml`, tagged to match either script's scope (see "Ansible" below).

## ArgoCD deploy: `--local`, no git required

`argocd app sync mlops-model-serving --local ./k8s` deploys straight from the local working tree --
per `--local`'s own `--help` text, "no git queries will be made." `argocd/application.yaml`'s
`syncPolicy` has no `automated:` block, so ArgoCD never reconciles on its own schedule -- nothing
deploys except this command, run either by the script or by hand. `repoURL` is set to the real GitHub
remote but isn't used by `--local` syncs; it's a placeholder so flipping `automated:` on later (after a
real push) would work without editing the file.

`scripts/end_to_end_pipeline.sh` sets up `argocd` CLI access for you (port-forward to `argocd-server` +
login using the initial-admin secret) and then calls this sync itself, immediately after training
completes -- safe because `argo submit --watch` blocks until training is genuinely done, so ordering is
guaranteed by the script's control flow, not by a human typing the command at the right moment. The
background port-forwards (argocd-server, and later model-service) are tracked in a single
`BACKGROUND_PIDS` array with one `trap cleanup_background_pids EXIT` -- don't add a second
`trap ... EXIT` in that script, it would silently replace the first and leak whichever port-forward
it doesn't cover.

## Argo Workflows UI access

`argo submit` (CLI) talks directly to the Kubernetes API using your own kubeconfig and needs no extra
setup. The web UI is a *different* auth path (through the argo-server component's own HTTP API) and
needs a bearer token:

```bash
kubectl port-forward svc/argo-workflows-server -n argo 2746:2746
# open http://localhost:2746 (plain http, not https -- this port doesn't terminate TLS)
kubectl create token argo-workflow -n argo   # paste as "Bearer <token>" in the UI's login screen
```

`argo-workflows/ui-rbac.yaml` (applied by terraform, see `tf/argo.tf`) grants the `argo-workflow`
ServiceAccount exactly enough access (get/list/watch/create on
workflowtemplates/workflows/cronworkflows, in the `argo` namespace) for this to work -- without it, the
token authenticates fine but gets 403 listing templates.

## Gotcha: `kubectl port-forward` does not load-balance

The base/challenger A/B split in `k8s/model-deployment.yaml` + `k8s/model-challenger-deployment.yaml` is
replica-ratio based -- kube-proxy round-robins across whichever pods `model-service` selects.
`kubectl port-forward svc/model-service` pins to **one** backend pod for the whole session, so curling in
a loop from your laptop always hits the same variant. To see the split, traffic has to originate *inside*
the cluster (`kubectl run sample-requests ...`, see README).

## Ansible (`ansible/playbook.yml`)

Kept alongside the shell scripts, not a replacement. Tagged to match either script's scope exactly:

- `--skip-tags reset --skip-tags pipeline` == `scripts/deploy.sh` (infra + image build, non-destructive)
- `--tags pipeline` (no `reset`) == `scripts/end_to_end_pipeline.sh` minus the destructive reset (train
  via `argo submit`, deploy via `argocd app sync --local`, sample)
- No flags == full destructive run, matching `end_to_end_pipeline.sh` exactly

The infra-setup tasks are tagged `always` so they still run under `--tags pipeline` -- Ansible skips all
untagged tasks whenever any `--tags` filter is given, so without `always` those tasks (including the
ones that set `postgres_host`/`postgres_password`) get silently skipped rather than just left alone.

## Dependency management

Add Python deps to `pyproject.toml`'s `[project.dependencies]` (or `[dependency-groups] dev`) and run
`uv lock`. Don't hand-edit `uv.lock`. `uv sync` creates `.venv` at the repo root -- gitignored, safe to
delete any time.

## Current pinned versions worth knowing about

- `tf/postgres.tf` uses `oci://registry-1.docker.io/bitnamicharts` (Bitnami's classic
  `charts.bitnami.com` repo is dead -- if this reverts to that repo, it's broken, not a style choice).
  Also needs `global.security.allowInsecureImages=true` and `auth.postgresPassword` (not
  `postgresqlPassword`).
- Helm provider is v3 syntax throughout (`kubernetes = {}` object, `set = [{...}]` list) -- v2-style
  `set {}` blocks will fail to parse.
- The `kubernetes` terraform provider is intentionally absent (nothing uses it; CRD resources go through
  `null_resource` + `kubectl apply`, always re-run on every `apply` -- see HISTORY.md for why).
- `pandas` is capped at `^2.3.3` (not 3.x) because `mlflow` requires `pandas<3` -- re-check with
  `uv lock` if `mlflow` is ever bumped further.
- Python 3.13, dependency-managed with `uv` (not Poetry -- `uv` requires a real PEP 621 `[project]`
  table, which is why the migration happened).
- `argo-workflows` helm chart is pinned with `crds.full=false` -- `crds.full=true` (the chart default)
  fails to install on some k8s API server versions with a CEL cost-budget error. See `tf/argo.tf`'s
  comment and HISTORY.md before changing this.

## Things intentionally left alone (parity with the parent repo, not in scope here)

- Postgres access uses a raw pod IP (`psql-postgresql-0`), patched into `feature_store.yaml` via `sed`
  (or Jinja templating, in the ansible path) and passed to the Argo Workflow as a parameter, even though
  `svc/psql-postgresql` exists. Pre-existing tech debt, unrelated to anything else here. (minio *did* get
  a real Service, since new manifests directly needed stable minio DNS; postgres's equivalent fix would
  be a separate, bigger change.)
- The video demo (`example_workflow.webm`) from the parent repo documented the old Seldon/rclone flow
  and was dropped rather than re-recorded.
