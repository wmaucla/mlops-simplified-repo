# AGENT.md

Notes for an AI agent (or new contributor) picking up this repo cold.

## What this repo is

A fork of [mlops-kubernetes](https://github.com/wmaucla/mlops-kubernetes) with three deliberate
architectural changes on top of the parent repo's minikube/terraform/postgres/feast/metaflow/mlflow/minio
stack:

1. **No Seldon Core.** Model serving, versioning, and A/B/canary traffic splitting are done with plain
   Kubernetes `Deployment` + `Service` objects instead of a dedicated model-serving mesh.
2. **ArgoCD for GitOps**, deployed via `argocd app sync mlops-model-serving --local ./k8s` -- fully
   local, no git commit or push required at all. ArgoCD's own `syncPolicy` has no `automated:` block (it
   never reconciles on its own schedule), but `scripts/end_to_end_pipeline.sh` *does* now run that sync
   command itself, right after training -- see "Training and deployment are decoupled at the
   ArgoCD-policy level, not the script level" below for why that's not a contradiction. See also "ArgoCD
   deploy: `--local`, no git required at all" -- getting to this design took an earlier, abandoned
   attempt (bridging the repo into the cluster via `minikube mount`) that's worth reading about too,
   since it's a real trap that's easy to reach for and harder to get out of than it looks.
3. **Argo Workflows is the pipeline execution engine.** `argo-workflows/pipeline-workflowtemplate.yaml`
   runs dataflow -> modelflow as a real Argo Workflow (`argo submit`), not raw `kubectl apply` of Pod
   manifests. Trains only -- deploying is a separate step the *script* sequences afterward, not something
   embedded in the workflow itself. See "Training and deployment are decoupled..." below for the full
   story, including four real bugs this surfaced.
4. **Ansible as a second automation option**, alongside (not replacing) `scripts/end_to_end_pipeline.sh`.

The repo has also been reorganized (`tf/`, `k8s/`, `jobs/`, `scripts/`, `argocd/`, `argo-workflows/`
instead of everything flat at the root) and every pinned version (terraform, providers, helm charts,
CLI tools, Python deps, Docker base image) was bumped to the newest version that was actually verified
to resolve/install/validate, as of 2026-08-27. See "Version upgrade notes" below for what that
research turned up.

## Repo layout and what's GitOps-managed vs. not

- `k8s/` -- steady-state serving manifests (`model-deployment.yaml`, `model-challenger-deployment.yaml`,
  `model-service.yaml`, `minio.yaml`). This is the ArgoCD `Application`'s `path`
  (`argocd/application.yaml`), but sync is manual-only -- see "Training and deployment are decoupled."
- `jobs/archive/` -- the *old* one-off metaflow pipeline `Pod` manifests (`restartPolicy: Never`, run
  once and exit), superseded by `argo-workflows/pipeline-workflowtemplate.yaml`. Kept for quick manual
  debugging (`kubectl apply -f jobs/archive/metaflow_dataflow_pod.yaml` still works standalone) but not
  applied by any script or terraform resource. They were originally kept *outside* `k8s/` even before
  being archived -- ArgoCD's selfHeal would have fought with completed/exited Pods (drift detection
  doesn't understand "this Job-like Pod is supposed to have exited").
- `debugging/` -- throwaway debug pods, not applied by any script.
- `tf/` -- all terraform. Run via `terraform -chdir=tf ...` from the repo root (or `cd tf`); every
  `file()`/local-exec path in `tf/*.tf` uses `${path.module}/../...` so it works either way.
- `argocd/`, `argo-workflows/` -- CRD manifests applied via the same `null_resource` + `local-exec
  kubectl apply` pattern the parent repo already used for `minio.yaml` (`tf/minio.tf`), since the
  `Application`/`WorkflowTemplate` CRDs only exist once their respective helm releases are up --
  `depends_on` handles the ordering. `argo-workflows/archive/` holds an earlier version of the
  WorkflowTemplate (+ the RBAC it needed) that also auto-deployed the model; not applied anywhere.
- `scripts/` -- `end_to_end_pipeline.sh` (full from-scratch bootstrap: minikube, terraform, image
  build, `argo submit` for training -- stops there and prints the manual ArgoCD deploy commands) and
  `deploy.sh` (infra-only: just `terraform apply`, nothing about the pipeline or model deploy). Both
  `cd` to the repo root via `dirname "${BASH_SOURCE[0]}"/..` at the top, so they work regardless of the
  caller's CWD -- always invoke them as `./scripts/whatever.sh`, not by `cd`-ing into `scripts/` first.
  `deploy.sh` used to be the model-serving deploy script (build image, `kubectl apply` model
  manifests, sample); that responsibility moved to ArgoCD manual sync (see below), and `deploy.sh` was
  repurposed to infra-only per explicit user request.

## ArgoCD deploy: `--local`, no git required at all

Deploying `k8s/` is `argocd app sync mlops-model-serving --local ./k8s`. The `--local` flag's own
`--help` text says it plainly: *"Path to a local directory. When this flag is present no git queries
will be made."* Confirmed live, repeatedly: it deploys straight from an uncommitted working tree --
`k8s/` has never been committed to git in this repo's history at any point this was tested, and the
sync still succeeds (`Phase: Succeeded`, `successfully synced (all tasks run)`, real `Deployment`/
`Service` objects created). `argocd/application.yaml`'s `syncPolicy` has no `automated:` block, so
nothing ever deploys except when this command (or the `--local`-free variants below) is run by hand --
no risk of ArgoCD racing to deploy a model that doesn't exist yet, which was the whole point.

**`scripts/end_to_end_pipeline.sh` sets up `argocd` CLI access for you.** The sync command itself stays
a manual, printed-not-run step (the whole point of the decoupling below), but getting the `argocd` CLI
into a state where that command *works* -- `kubectl port-forward svc/argocd-server -n argocd 8443:443`
plus `argocd login` -- isn't a deploy action, so the script does that part automatically: it starts the
port-forward in the background, waits for `/healthz` to respond, fetches the initial admin password via
`kubectl`, and logs in. `argocd` CLI config is per-user on the machine (not per-terminal), so this login
carries over to any other terminal too -- run the printed `argocd app sync` command from wherever's
convenient once the script gets there. This was added after a live user hit `FATA[0000] Failed to
establish connection to localhost:8443: dial tcp 127.0.0.1:8443: connect: connection refused` trying the
sync command with no port-forward running, then separately burned a full 10-minute wait-loop timeout
because every sync attempt kept failing the same way -- both are exactly what this automation prevents.
The background port-forward is tracked in a `BACKGROUND_PIDS` array and killed by a single `trap ...
EXIT` set once near the top of the script (Step 10's model-service port-forward reuses the same array
and trap -- don't add a second `trap ... EXIT` anywhere in this script, it would silently replace the
first one and leave whichever port-forward it doesn't cover running after the script exits).

`repoURL` in `argocd/application.yaml` is the real GitHub remote
(`https://github.com/wmaucla/mlops-simplified-repo.git`). It's a required field on the `Application`
object but genuinely isn't used for `--local` syncs -- it's there so that flipping `syncPolicy.automated`
back on later (after an actual `git push`, not just a commit) would work without touching this file.
Don't read its presence as meaning ArgoCD needs GitHub; it doesn't, for how this repo actually deploys.

**If you use the non-`--local` sync commands instead** (`kubectl patch application ... sync` or
`argocd app sync mlops-model-serving` without `--local`), those *do* go through the normal git-history
path against `repoURL` -- which now means an actual `git push` to GitHub, not just a local commit, since
`repoURL` points at the real remote (see below for why it isn't a local path anymore).

### Abandoned approach: bridging the repo in via `minikube mount` + a repoURL of `file://...`

An earlier version of this repo made `repoURL` a `file://` path inside the argocd-repo-server
container, bridged in from the host via `minikube mount` + a `hostPath` volume, specifically so that a
**local `git commit` (no push)** would be enough for a normal (non-`--local`) sync to pick up a change.
It was made to work, and fully live-verified -- but it was abandoned in favor of `--local` once that
turned out to need no git involvement at all, which is a strictly better fit for "fully local, no race
condition." If you're tempted to rebuild something like it (e.g. wanting `syncPolicy.automated` to react
to local commits without `--local` or a push), know that all of the following were real, live-confirmed
problems, not hypotheticals -- this is not a five-minute change:

1. **minikube can't see the host filesystem** -- it runs in its own VM/container. Would need
   `minikube mount "<repo-root>:/mnt/mlops-simplified-repo"`, live in its own terminal, forever.
2. **`terraform apply` cannot reliably start that mount itself.** A `null_resource` with a `local-exec`
   provisioner running `nohup minikube mount ... &` reported success, but the mount process was already
   gone by the next command, leaving a broken `Input/output error` mountpoint rather than a clean absent
   one -- worse than not trying. Terraform's local-exec provisioner does not preserve
   detached/backgrounded child processes past its own lifetime, even though the *exact same command* run
   directly in a shell (or via a properly-tracked background process) survives fine indefinitely.
3. Along the way: `disown` is a bash-ism, not a POSIX `sh` builtin -- `local-exec` always runs via
   `/bin/sh -c ...` regardless of the login shell, and this system's `/bin/sh` is `dash`.
4. **Kubernetes hostPath volumes default to private mount propagation.** Needed
   `mountPropagation: HostToContainer` on the volumeMount, or a pod started before the node-side mount
   was fully (re-)established wouldn't see live content.
5. **Git's dubious-ownership check blocks a FUSE-mounted repo.** The mounted files keep the host's UID,
   which doesn't match the repo-server container's user -- needed `GIT_CONFIG_COUNT=1` /
   `GIT_CONFIG_KEY_0=safe.directory` / `GIT_CONFIG_VALUE_0=*` as `repoServer.env`.
6. **A bare filesystem path as `repoURL` doesn't work; needs the `file://` scheme.**
   `repoURL: /mnt/mlops-simplified-repo` (no scheme) failed with `failed to list refs: repository not
   found`; `repoURL: file:///mnt/mlops-simplified-repo` was required.
7. **Even after all of the above worked, the mount itself kept going stale.** A `minikube delete`
   (i.e. every `end_to_end_pipeline.sh` run) destroys the VM the mount was bound to; a *new* `minikube
   mount` process has to be started afterward, and a `pgrep`-based liveness check can be fooled by a
   zombie process entry that matches the command line but no longer corresponds to a real, working
   mount (confirmed live: `pgrep` found a PID, `ps -p` on that same PID found nothing). This is the
   failure mode that made the whole approach not worth the ongoing operational cost, independent of how
   much of the above got fixed.

None of this machinery exists in the current config -- if you see a `minikube mount` step, a
`repoServer` hostPath volume, or a `check_minikube_mount` resource reappear in `tf/argo.tf`, that's a
regression back to the abandoned approach, not a style choice.

## Training and deployment are decoupled at the ArgoCD-policy level, not the script level

This distinction matters and is easy to misread from a first glance at `argocd/application.yaml`, so
read this before "fixing" anything here.

`argo-workflows/pipeline-workflowtemplate.yaml` runs dataflow -> modelflow and stops -- it does **not**
deploy the trained model itself. An earlier version of the template *did* auto-deploy as a third DAG
step (`deploy-model`); that version worked, was live-verified end-to-end, and is kept at
`argo-workflows/archive/pipeline-workflowtemplate-with-inline-deploy.yaml` (+ the RBAC it needed, at
`argo-workflows/archive/rbac-for-inline-deploy.yaml`) for reference. It was removed because deploying
should be sequenced strictly *after* training is confirmed done, not embedded as a DAG step that could
in principle be reached before `modelflow` truly finished uploading the model.

`argocd/application.yaml`'s `syncPolicy` has no `automated:` block, and that part hasn't changed --
ArgoCD itself never reconciles `k8s/` on its own schedule. That's the actual race this was protecting
against: ArgoCD's own background reconciliation loop syncing at some unpredictable moment, possibly
before a model exists in minio.

**`scripts/end_to_end_pipeline.sh` *does* now trigger the deploy automatically** -- it calls
`argocd app sync mlops-model-serving --local ./k8s` itself, as an explicit, sequenced step, immediately
after `argo submit --watch` (Step 8) has already blocked until training genuinely completed. This is
safe for the same reason the removed `deploy-model` DAG step wasn't: ordering is guaranteed by the
script's own control flow (a synchronous CLI call after a blocking one, not two independent schedules
that might interleave badly), not by a human being the one to type the command. This changed mid-session
after a live user explicitly asked "can you not run `argocd app sync` in the script automatically?" --
if you're wondering whether this is intentional, it is, and reverting it isn't in scope on its own; ask
first.

If you want to deploy independently of the script (e.g. after hand-editing `k8s/`), run
`argocd app sync mlops-model-serving --local ./k8s` yourself -- same command, same mechanism, and it
plays nicely with the script's own wait loop (Step 10) if that happens to be running concurrently, since
that loop just polls `model-server`'s status regardless of who or what triggered the sync.

### Four real bugs, found only by actually running the pipeline against a live cluster

None of these were guessable from reading the code or from package changelogs -- they only showed up by
submitting real Argo Workflow runs against a live postgres/minio and watching them fail, fixing, and
resubmitting, repeatedly, until a run went fully green end-to-end (dataflow -> modelflow ->
model-server pods healthy -> real `/predict` response). If a future dependency bump breaks the pipeline
again, re-running it live and reading the actual pod logs (`kubectl logs -n argo <pod> -c main`) is the
only reliable way to find out why -- these bugs all produced tracebacks that were specific enough to
diagnose, but none of them were things static analysis would have caught.

1. **`numpy>=2.0` changed `repr(np.float64(x))`** from `'x'` to `'np.float64(x)'`. `dataflow.py`'s
   `data_upload` step passed numpy scalars straight into a `psycopg2` query; `psycopg2` fell back to
   `repr()` for the unrecognized type, so `np.float64(0.222...)` ended up embedded *literally* in the
   generated SQL, which Postgres parsed as a schema-qualified function call:
   `psycopg2.errors.InvalidSchemaName: schema "np" does not exist`. Worse for the `class` column:
   `numpy.int64` has no fallback adapter *at all* -- `psycopg2.ProgrammingError: can't adapt type
   'numpy.int64'`. Fix (`app/dataflow.py`): cast to native Python types (`float(...)`, `int(...)`)
   before building the query tuple. Verified directly against the pinned `psycopg2`/`numpy` versions via
   `psycopg2.extensions.adapt()`, not just inferred from the traceback.
2. **`feast`'s `PostgreSQLConfig.sslmode` defaults to `"require"`.** This local dev Postgres has no TLS
   configured, so `feast apply`'s offline-store schema-inference step failed with
   `psycopg.OperationalError: connection failed: ... server does not support SSL, but SSL was required`.
   This only affects feast's *offline store* connection (via `psycopg3`) -- the direct `psycopg2`
   connections `dataflow.py` itself makes were unaffected, which is why `data_upload` could succeed while
   the very next step (`apply_data`, which shells out to `feast apply`) failed. Fix: added
   `sslmode: disable` to `offline_store:` in `app/feast/feature_store.yaml` (and the matching Jinja
   template, `ansible/templates/feature_store.yaml.j2`).
3. **`mlflow` 3.x's registered `ModelVersion.source` is a `models:/<id>` logical URI**, not a raw
   `file://` filesystem path like it was in mlflow 2.x. `modelflow.py`'s `model_upload` step did
   `self.mv.source.replace("file://", "")` to get a local path -- that's a no-op on a `models:/...`
   string, so it tried to open a literal path named `models:/m-<hash>/model.pkl` and got
   `FileNotFoundError`. Fix: use `mlflow.artifacts.download_artifacts(artifact_uri=self.mv.source)`,
   which resolves *any* mlflow URI scheme to a real local path -- forward-compatible instead of assuming
   a specific scheme.
4. **Cross-namespace Kubernetes DNS + kubectl namespace defaulting**, not a dependency bug but a real
   deploy-time issue found the same way: `argo-workflows/pipeline-workflowtemplate.yaml`'s steps run in
   the `argo` namespace, but `modelflow.py`'s default `MINIO_ENDPOINT` (`http://minio:9000`) is a bare
   service name that only resolves within minio's own namespace (`default`) --
   `botocore.exceptions.EndpointConnectionError`. Fixed by setting `MINIO_ENDPOINT` explicitly to
   `http://minio.default.svc.cluster.local:9000` in the `modelflow-step` container env. Separately (in
   the archived inline-deploy version), `kubectl apply -f -` run from a pod in `argo` defaults to
   operating on the `argo` namespace unless told otherwise -- `kubectl apply -n default -f -` was
   required, even though the manifest itself doesn't specify a namespace.

## Gotcha: terraform state survives `minikube delete`, and null_resource has no drift detection

Found live, mid-session, by a real user run of `scripts/end_to_end_pipeline.sh` hitting `Error: failed
to submit workflow: ... workflowtemplates.argoproj.io "mlops-pipeline" not found` right after a clean
`minikube delete && minikube start && terraform apply`.

Root cause: `tf/terraform.tfstate` is a file on the host machine, not inside the cluster -- it survives
`minikube delete` untouched. `helm_release` resources happen to be fine across a reset anyway, because
terraform can query the cluster during refresh, see the release is genuinely gone, and recreate it
(confirmed live: after a reset, `terraform apply` correctly recreated all five helm releases). But the
`null_resource` + `local-exec kubectl apply` resources (`apply_minio_yaml`, `apply_argocd_application`,
`apply_argo_workflows_pipeline` in `tf/minio.tf`/`tf/argo.tf`) used to trigger on `sha1(file(...))` --
since the *file* didn't change across the reset, terraform saw no diff and skipped re-running them,
even though the objects they create were wiped out along with the rest of the cluster.
`null_resource` has no drift-detection mechanism at all; it has no way to know its previous kubectl
apply's effects no longer exist.

**Fix, in two parts:**
1. Those three `null_resource` triggers were changed to `always_run = timestamp()` -- always re-run on
   every `apply`, safe because `kubectl apply` is idempotent.
2. `scripts/end_to_end_pipeline.sh` now also deletes `tf/terraform.tfstate`
   (+ `.terraform.tfstate.backup` + `.terraform/`) immediately after `minikube delete`, so terraform
   starts every run with zero prior-state assumptions at all -- this doesn't depend on trigger #1
   being correct for every resource type, current or future; a wiped cluster always gets a from-scratch
   `terraform apply` with nothing to compare against. `scripts/deploy.sh` does *not* do this (it doesn't
   reset minikube, so wiping state there would be destructive to a cluster the user wants to keep).

(This section originally also covered a `check_minikube_mount` resource and stale-mount cleanup logic
in `end_to_end_pipeline.sh` -- both were removed once ArgoCD deploys switched to `--local`, which needs
no mount at all. See "ArgoCD deploy: `--local`, no git required at all" above.)

## Gotcha: `kubectl port-forward` does not load-balance

The base/challenger A/B split in `k8s/model-deployment.yaml` + `k8s/model-challenger-deployment.yaml`
is replica-ratio based -- kube-proxy round-robins across whichever pods `model-service` selects.
`kubectl port-forward svc/model-service` resolves to **one** backend pod for the whole session, so
curling in a loop from your laptop always hits the same variant. To actually see the split, traffic has
to originate *inside* the cluster (`kubectl run sample-requests ...`, see README). This is unrelated to
Seldon's removal specifically -- Seldon's own envoy mesh did the weighting internally, so this
limitation didn't exist in the parent repo, but it's inherent to plain `Deployment`/`Service` and not
something to try to "fix" in the code.

## Ansible (`ansible/`)

Deliberately kept *alongside* `scripts/end_to_end_pipeline.sh` (named `cursor_steps.sh` when this was
written, since renamed), not as a replacement -- the user explicitly asked for both to exist.
`ansible/playbook.yml` runs the *pre-decoupling* sequence -- dataflow/modelflow as plain
`kubernetes.core.k8s`-applied Pods (not an Argo Workflow) and an auto-deploy+sample at the end -- using
`kubernetes.core.k8s`/`k8s_info` modules and Jinja templating (`ansible/templates/feature_store.yaml.j2`)
instead of raw `kubectl apply` + `sed`. It was not updated when the shell-script path moved to Argo
Workflows + manual ArgoCD deploy; it's a distinct, self-contained flow, not kept in lockstep. Two real
bugs were found and fixed by actually running it (`--check` mode, plus non-check runs of the read-only
lookup tasks) against a live cluster, not just syntax-checking:

- **`kubernetes.core.k8s` requires an explicit `namespace` in the resource definition.** Unlike
  `kubectl apply -f pod.yaml`, which infers the namespace from the current context, the inline Pod
  definitions for the dataflow/modelflow steps failed with `"Namespace is required for v1.Pod"` until
  `namespace: default` was added directly to each definition's `metadata`.
- **The wait-for-completion loops crash instead of retrying if the pod doesn't exist yet.**
  `until: foo.resources[0].status.phase in [...]` throws `list object has no element 0` when
  `resources` is empty (pod not created yet, or -- as hit while testing -- `--check` mode simulating
  the apply rather than really running it). Fixed to
  `until: foo.resources | length > 0 and foo.resources[0].status.phase in [...]` on both the dataflow
  and modelflow wait tasks.

**What was and wasn't verified:** `--syntax-check` passes; a `--check` run against a real live cluster
exercised terraform invocation, the postgres pod/secret lookups (with real extracted IP/password),
Jinja templating, and the k8s apply calls (with the namespace fix, `changed: true` as expected). The
final "wait for the pod to actually finish, then port-forward and sample it" portion was not exercised
end-to-end with real (non-`--check`) side effects, because doing so would have meant either destroying
the live cluster this was tested against (the `reset`-tagged minikube delete/start) or re-running the
full data/model pipeline redundantly against someone else's active session. If you hit issues there,
that's the least-tested part of the playbook.

## Version upgrade notes (as of 2026-08-27)

Everything below was verified against live sources (PyPI JSON API, terraform registry API, helm repo
`index.yaml`s, GitHub releases API, Docker Hub tags API, an actual `terraform validate` with a real
1.16.0 binary, an actual `uv lock` + `uv sync`, and -- for the Docker/Python stack specifically -- a
real `docker build` against minikube's own docker daemon plus `docker run` smoke tests inside the
resulting image) -- not guessed.

- **Bitnami's classic `charts.bitnami.com/bitnami` repo is dead.** `curl`ing its `index.yaml` returns
  empty/access-denied now (Bitnami retired the free classic repo in favor of
  `oci://registry-1.docker.io/bitnamicharts/*`). `tf/postgres.tf` was migrated to the OCI source,
  chart version `18.8.13` (Postgres 18). This chart also now requires
  `global.security.allowInsecureImages=true` to use the free/unpinned `latest` image tag, and the
  password key renamed from `postgresqlPassword` to `auth.postgresPassword`. If you see `postgres.tf`
  using the old `charts.bitnami.com` repo again for some reason, that's a regression, not a style choice.
- **Helm provider v2 -> v3 is a breaking syntax change**, not just a version bump: the `kubernetes {}`
  block in `provider "helm"` became a `kubernetes = {}` object, and `set {}` blocks in `helm_release`
  became `set = [{...}]` list attributes. `tf/base.tf` and `tf/postgres.tf` already use the new syntax.
  If you add a new `helm_release` with `set {}` blocks (old syntax), it will fail to parse.
- **The `kubernetes` terraform provider was dropped.** It was declared in the parent repo's `base.tf`
  but never actually consumed by any `kubernetes_*` resource (confirmed by grep) -- same story as the
  `kubectl` provider being dropped earlier. All CRD-based resources (ArgoCD `Application`, Argo
  `WorkflowTemplate`) go through `null_resource` + `kubectl apply` instead, matching the existing
  `minio.yaml` pattern, so there's no need for the `kubernetes` provider even with Argo added.
- **`mlflow` 3.x caps `pandas` at `<3`.** A resolver lock failed with pandas `>=3.0.5` + mlflow
  `>=3.15.2` ("mlflow (3.15.2) depends on pandas (<3)") -- a real conflict caught by the resolver, not
  a guess. `pandas` is pinned to `>=2.3.3,<3.0.0` (the newest 2.x release) instead of the
  nominally-newer 3.x line. If you bump `mlflow` again later, re-run `uv lock` and see if this cap has
  lifted.
- **Dependency management is `uv`, not Poetry.** The project started out on Poetry; it was migrated to
  `uv` (PEP 621 `[project]` table in `pyproject.toml`, `[dependency-groups] dev = [...]` for
  black/ruff, `[tool.uv] package = false` since this is an application with no installable root
  package, `uv.lock` instead of `poetry.lock`). The trigger was `uv` refusing to read the old
  Poetry-only-format `pyproject.toml` (`error: No \`project\` table found in: pyproject.toml`) --
  `uv` requires a real PEP 621 `[project]` table, unlike Poetry which tolerates a legacy
  `[tool.poetry]`-only file. If you see `poetry.lock` or `[tool.poetry.dependencies]` reappear, that's
  a regression.
- **Python bumped 3.11 -> 3.13**, and this one is fully live-verified, not just metadata-checked: a
  real `docker build -t pipeline .` was run against minikube's own docker daemon (see "Docker/minikube
  API version mismatch" below for the gotcha that required), `uv sync --locked --no-dev` resolved and
  installed all 145 packages cleanly under Python 3.13.15, and `docker run pipeline python -c
  "import pandas, sklearn, metaflow, mlflow, feast, boto3, numpy"` succeeded inside the actual built
  image. The pandas/sklearn preprocessing-and-training code path from `dataflow.py`/`modelflow.py` was
  also smoke-tested directly (not just imported) under this same Python 3.13 environment.
- **Docker/minikube docker daemon API version mismatch.** If `docker build`/`docker run` fail after
  `eval $(minikube docker-env)` with `client version X is too new. Maximum supported API version is
  Y`, it's because the host's `docker` CLI negotiates a newer API version than minikube's internal
  dockerd supports. Fix: `export DOCKER_API_VERSION=<Y>` (the max version the error message reports)
  alongside the `minikube docker-env` eval. Not specific to this repo, but easy to hit here since the
  Dockerfile is normally built straight into minikube's daemon.
- **Argo Workflows RBAC and the whole pipeline *have* now been tested against a live cluster** -- this
  used to say otherwise, when the design was still "reasoned from `values.yaml` comments, not
  exercised." It's since been run end-to-end for real, repeatedly, fixing real failures each time (see
  "Training and deployment are decoupled" above for the four bugs that turned up).
  `tf/argo.tf` sets `workflow.serviceAccount.create=true` so the chart creates the `argo-workflow`
  ServiceAccount that `pipeline-workflowtemplate.yaml` runs as; no extra RBAC beyond what the chart
  itself wires up is needed, because the active (non-archived) template never touches the k8s API --
  it's training-only.
- CLI tool versions in the README (minikube, kubectl/kubernetes, helm, k9s, terraform) were pulled from
  each project's own release feed (GitHub releases API / `dl.k8s.io/release/stable.txt` /
  checkpoint-api.hashicorp.com) at write time. These will drift; treat them as "current as of when this
  was written," same as the parent repo's original versions section already was.

## Dependency management

Add new Python dependencies to `pyproject.toml`'s `[project.dependencies]` (or `[dependency-groups]
dev` for dev-only tools) and run `uv lock` to regenerate `uv.lock`. Don't hand-edit `uv.lock`. `uv sync`
creates `.venv` at the repo root -- it's gitignored, safe to delete and regenerate any time.

## Things intentionally left alone (parity with the parent repo, not in scope here)

- Postgres access still uses a raw pod IP (`psql-postgresql-0`'s pod IP) patched into
  `feature_store.yaml` via `sed`, and passed to the Argo Workflow as the `postgres-host` parameter,
  even though a real `svc/psql-postgresql` service exists from the Bitnami helm chart. Pre-existing tech debt in the
  parent repo, unrelated to anything above -- didn't touch it to keep changes focused. (minio *did* get
  a real Service, because the new model-serving/Argo manifests directly needed stable minio DNS to
  exist; postgres's equivalent fix would be a bigger, separate change touching `dataflow.py`.)
- The video demo (`example_workflow.webm`) from the parent repo documents the old Seldon/rclone flow
  and was dropped rather than re-recorded.
