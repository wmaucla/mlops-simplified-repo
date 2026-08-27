# HISTORY.md

Detailed "how we got here" narratives for the facts summarized in [AGENT.md](AGENT.md) -- bugs found,
approaches tried and abandoned, and what live-verification actually involved. Not needed to work in this
repo day to day; read it when you want the full evidence behind a claim in AGENT.md, or when debugging
something that smells similar to one of these.

## MLflow integration: five real bugs, found only by actually training against it

Adding the mlflow tracking server (`k8s/mlflow.yaml`) looked done after the pod came up healthy and
answered `curl` -- it took a genuine `argo submit` training run to surface all five of these, each
only visible once real traffic hit the server from the actual client (the modelflow-step pod), not
from manual `curl`/`kubectl exec` checks against the server alone:

1. **mlflow 3.x's DNS-rebinding-protection middleware rejects cross-namespace Service DNS by
   default.** Training failed with `mlflow.exceptions.MlflowException: ... 403 ... Invalid Host
   header - possible DNS rebinding attack detected` the moment `model_training` called
   `mlflow.set_experiment()`. The server logs *did* warn about this at startup ("Security middleware
   enabled with default settings (localhost-only)"), but a manual `kubectl port-forward` + `curl`
   check didn't catch it -- port-forwarded traffic's `Host` header is `localhost`, which the default
   allow-list covers; only the real client path (`mlflow.default.svc.cluster.local`, used because the
   client runs in `argo`, not `default`) triggers the block. Fixed with `--allowed-hosts=*` on the
   server (mlflow's own documented escape hatch for this, "not recommended for production" per its
   own `--help` -- acceptable here for a single-tenant local demo cluster).
2. **Sharing postgres database "mydb" with feast broke training outright, not just mlflow.** The
   first attempt pointed mlflow's `--backend-store-uri` at the same database dataflow.py/feast
   already use, reasoning that separate table names wouldn't collide. They don't -- but
   `dataflow.py`'s `create_db` step does `DROP DATABASE IF EXISTS mydb` on every run to reset it, and
   postgres refuses to drop a database with open connections: `psycopg2.errors.ObjectInUse: database
   "mydb" is being accessed by other users` (mlflow's own connection pool). A dedicated `mlflow`
   database sidesteps this entirely -- and is correct anyway, since sharing would have meant every
   training run also silently wiped mlflow's own run history.
2a. **The initial fix for #2 -- a `createdb || true` initContainer -- was itself broken**, found on
   the very next fresh `minikube start`: the container ran before cluster DNS had fully warmed up,
   failing with `createdb: error: could not translate host name "psql-postgresql.default.svc.cluster.
   local" to address: Temporary failure in name resolution`. `|| true` swallowed that exactly like it
   swallows the harmless "already exists" case, so the pod reported healthy while the database was
   never actually created -- mlflow then sat retrying a doomed connection forever
   (`FATAL: database "mlflow" does not exist`), and any training run submitted in that window failed.
   This one was live and user-facing: a real training run was mid-flight against a freshly booted
   cluster when it hit exactly this. Fixed by replacing `|| true` with a bounded retry loop (30
   attempts, 2s apart) that only exits 0 on genuine success or a confirmed "already exists", and
   exits 1 (visibly failing pod init, not a silent no-op) if it never manages either.
3. **The base `ghcr.io/mlflow/mlflow` image has no `ENTRYPOINT`.** Supplying only `args: [server,
   ...]` in the Deployment made Kubernetes treat the literal string `"server"` as the executable
   (`exec: server: executable file not found in $PATH`, exit 127) -- `command: [mlflow]` has to be
   set explicitly.
4. **Artifact operations (`mlflow.register_model()`, autologging) run S3 calls from the *client*, not
   proxied through the tracking server**, even with `--serve-artifacts` enabled server-side (that flag
   only matters if the run's artifact root uses the `mlflow-artifacts:/` scheme; this repo's
   `--default-artifact-root=s3://mlflow-artifacts/` doesn't). `model_registry` failed with
   `botocore.exceptions.NoCredentialsError: Unable to locate credentials` because the modelflow-step
   container had `MLFLOW_TRACKING_URI` set but no `MLFLOW_S3_ENDPOINT_URL`/`AWS_ACCESS_KEY_ID`/
   `AWS_SECRET_ACCESS_KEY` -- those need to be on the *client* pod, matching what the server itself
   uses, not just the server.

Also found in the same debugging pass, unrelated to mlflow specifically but only surfaced by a
genuinely failed training run (every prior run in this repo's history had happened to succeed, so
this path had never actually been exercised before): **`argo submit --watch`'s own exit code is not
reliable for detecting a failed workflow.** Confirmed live with a deliberately-broken submission --
the workflow's final phase was `Failed`, but `argo submit --watch` still returned exit code `0`. Any
script trusting `if ! argo submit --watch ...; then exit 1; fi` (as `scripts/end_to_end_pipeline.sh`
and the ansible `pipeline`-tagged task both did) would silently fall through to deploying/sampling
after a training failure instead of stopping. Fixed in both places the same way: submit with a
deterministic `--name`, then separately check the real phase afterward --
`kubectl get workflow -n argo "$NAME" -o jsonpath='{.status.phase}'` for the shell scripts,
`kubernetes.core.k8s_info` + `failed_when` for ansible -- rather than trusting the CLI's own exit
code.

## Abandoned approach: bridging the repo into the cluster via `minikube mount`

An earlier version of this repo made `argocd/application.yaml`'s `repoURL` a `file://` path inside the
argocd-repo-server container, bridged in from the host via `minikube mount` + a `hostPath` volume,
specifically so that a **local `git commit` (no push)** would be enough for a normal (non-`--local`)
ArgoCD sync to pick up a change. It was made to work, and fully live-verified -- but it was abandoned in
favor of `argocd app sync --local` once that turned out to need no git involvement at all, which is a
strictly better fit for "fully local, no race condition." If you're tempted to rebuild something like it
(e.g. wanting `syncPolicy.automated` to react to local commits without `--local` or a push), know that
all of the following were real, live-confirmed problems, not hypotheticals -- this is not a five-minute
change:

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

## Training/deploy decoupling: why it changed twice

`argo-workflows/pipeline-workflowtemplate.yaml` originally had a third DAG step, `deploy-model`, that
auto-deployed right after `modelflow`. It worked and was live-verified end-to-end, but was deliberately
removed (kept for reference at `argo-workflows/archive/pipeline-workflowtemplate-with-inline-deploy.yaml`
+ `argo-workflows/archive/rbac-for-inline-deploy.yaml`) -- deploying should be sequenced strictly *after*
training is confirmed done, not embedded as a DAG step that could in principle be reached before
`modelflow` truly finished uploading the model.

That produced a script that trained but printed the deploy command rather than running it. Later, a live
user explicitly asked "can you not run `argocd app sync` in the script automatically?" -- `scripts/
end_to_end_pipeline.sh` was changed to call the sync itself, right after `argo submit --watch` blocks
until training genuinely completes. This is safe for the same reason the removed `deploy-model` DAG step
wasn't: ordering is guaranteed by the script's own control flow (a synchronous CLI call after a blocking
one), not by a human being the one to type the command. `argocd/application.yaml`'s `syncPolicy` itself
never gained an `automated:` block through either change -- ArgoCD itself still never reconciles on its
own schedule, which was always the actual race being avoided.

## Four real bugs, found only by actually running the pipeline against a live cluster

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

## Incident: terraform state survives `minikube delete`, and `null_resource` has no drift detection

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
1. Those `null_resource` triggers were changed to `always_run = timestamp()` -- always re-run on every
   `apply`, safe because `kubectl apply` is idempotent.
2. `scripts/end_to_end_pipeline.sh` now also deletes `tf/terraform.tfstate`
   (+ `.terraform.tfstate.backup` + `.terraform/`) immediately after `minikube delete`, so terraform
   starts every run with zero prior-state assumptions at all -- this doesn't depend on trigger #1
   being correct for every resource type, current or future; a wiped cluster always gets a from-scratch
   `terraform apply` with nothing to compare against. `scripts/deploy.sh` does *not* do this (it doesn't
   reset minikube, so wiping state there would be destructive to a cluster the user wants to keep).

(This incident originally also involved a `check_minikube_mount` resource and stale-mount cleanup logic
in `end_to_end_pipeline.sh` -- both were removed once ArgoCD deploys switched to `--local`, which needs
no mount at all.)

## Argo Workflows UI: a separate auth path from the CLI, discovered live

`argo submit` talks directly to the Kubernetes API using your own kubeconfig -- it was working fine well
before anyone tried the web UI. Attempting the UI cold surfaced a chain of real findings:

- The service listens on **plain HTTP**, not HTTPS -- `curl -k https://localhost:2746/...` got
  `connection reset by peer`; `http://` got a proper (401) response.
- The API requires a bearer token. `argo auth token` (the CLI's own helper for this) failed with
  `Error: could not find a token`, because minikube's default kubeconfig context authenticates via
  client certificate, not a bearer token -- there's nothing for that command to extract.
- `kubectl create token argo-workflow -n argo` (minting a token for the SA the workflow itself already
  runs as) authenticates fine (200 on `/api/v1/info`) but was **403 Forbidden** listing
  WorkflowTemplates -- confirming the UI's HTTP API enforces its own RBAC on the token's identity,
  entirely separate from whatever `argo submit`'s direct-to-Kubernetes-API path needs.
- A scoped `Role` (`get`/`list`/`watch`/`create` on `workflowtemplates`/`workflows`/`cronworkflows` in
  the `argo` namespace, bound to the same `argo-workflow` ServiceAccount) was tested first with a
  throwaway cluster-admin-bound SA to confirm the *mechanism* works at all, then narrowed down and
  verified sufficient on its own -- listing templates and actually submitting a real workflow via the
  UI's own submit API endpoint both succeeded. That Role now lives at `argo-workflows/ui-rbac.yaml`,
  applied by terraform, so `kubectl create token argo-workflow -n argo` works out of the box with no
  ad-hoc RBAC required.

## Ansible: bugs found bringing it into parity with the shell scripts

`ansible/playbook.yml` originally predated the Argo Workflows / ArgoCD-deploy architecture entirely --
it ran dataflow/modelflow as plain `kubernetes.core.k8s`-applied Pods and auto-deployed+sampled at the
end, kept as "a distinct, self-contained flow, not kept in lockstep" with the shell scripts. It was later
rewritten to use `argo submit` and `argocd app sync --local`, tagged so `--tags pipeline` matches
`end_to_end_pipeline.sh` and `--skip-tags reset --skip-tags pipeline` matches `deploy.sh` exactly. Two
real bugs turned up doing this, both found by actually running the playbook against a live cluster, not
by reading it:

- **`kubernetes.core.k8s` requires an explicit `namespace` in the resource definition.** Unlike
  `kubectl apply -f pod.yaml`, which infers the namespace from the current context, inline Pod
  definitions failed with `"Namespace is required for v1.Pod"` until `namespace: default` was added
  directly to each definition's `metadata`.
- **Ansible skips all untagged tasks when any `--tags` filter is given.** Running `--tags pipeline` alone
  failed immediately with `'postgres_host' is undefined`, because the fact-setting task (and the rest of
  the infra-setup tasks) have no tags and were silently skipped -- not because of `--skip-tags`, but
  because `--tags` on its own excludes anything not tagged. Fixed by wrapping the whole infra-setup
  sequence in a `block:` tagged `always` (the reserved Ansible tag meaning "run regardless of
  `--tags`/`--skip-tags` filtering elsewhere in this play"), confirmed live afterward: a full
  `--tags pipeline` run went 21/21 tasks green, training a real model and getting a real prediction back.

Earlier in development, before the Argo/ArgoCD rewrite, a related bug existed in the (now-replaced)
raw-Pod wait loops: `until: foo.resources[0].status.phase in [...]` threw `list object has no element 0`
when `resources` was empty (pod not created yet, or `--check` mode simulating rather than really
running). That specific code no longer exists, but the lesson generalizes: any `until` condition
indexing into a `k8s_info` result should check `length > 0` first.

## Version research: how the version bumps were actually verified

Every pinned version bump this session (terraform, providers, helm charts, CLI tools, Python deps,
Docker base image) was checked against a live source rather than guessed -- PyPI's JSON API, the
terraform registry API, each helm repo's own `index.yaml`, GitHub's releases API, Docker Hub's tags API.
Two upgrades were verified even more directly:

- **Terraform + the helm provider v3 migration**: validated with a real 1.16.0 binary (installed via
  `asdf install terraform 1.16.0`, not assumed present), against the *actual* new v3 HCL syntax -- not
  just read from a changelog.
- **The Python/uv/Docker stack**: a real `docker build` was run against minikube's own docker daemon,
  followed by `docker run` smoke tests inside the resulting image (`import pandas, sklearn, metaflow,
  mlflow, feast, boto3, numpy` all succeeding under Python 3.13.15), plus the pandas/sklearn
  preprocessing-and-training code path from `dataflow.py`/`modelflow.py` exercised directly (not just
  imported) in that same environment. `uv sync --locked --no-dev` resolved and installed all 145
  packages cleanly.

The `pandas` cap at `<3` (see AGENT.md) was found by `uv lock` itself failing outright with pandas
`>=3.0.5` + `mlflow >=3.15.2` ("mlflow (3.15.2) depends on pandas (<3)") -- a real resolver conflict, not
a guess from reading mlflow's changelog.
