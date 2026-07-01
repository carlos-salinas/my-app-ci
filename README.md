# my-app-ci

Tekton CI pipeline for [my-app](https://github.com/carlos-salinas/my-app) that builds a container image and updates the [my-app-gitops](https://github.com/carlos-salinas/my-app-gitops) deployment manifest.

## Pipeline flow

```mermaid
flowchart LR
  A[git-clone<br/>my-app] --> B[buildah<br/>build + push]
  B --> C[git-clone<br/>my-app-gitops]
  C --> D[gitops-change-image<br/>update deploy.yaml]
  D --> E[git-cli<br/>commit + push]
  E --> F[OpenShift GitOps<br/>Argo CD sync]
```

| Task | Type | Purpose |
|------|------|---------|
| `git-clone` | Operator Task (`openshift-pipelines`) via **cluster resolver** | Clone application and GitOps repositories |
| `buildah` | Operator Task (`openshift-pipelines`) via **cluster resolver** | Build and push the container image |
| `gitops-change-image` | Custom Task (this repo) | Patch `bgd/base/deploy.yaml` with the new image digest |
| `git-cli` | Operator Task (`openshift-pipelines`) via **cluster resolver** | Commit and push the GitOps change |

## Prerequisites

- OpenShift Pipelines operator installed (catalog Tasks live in the `openshift-pipelines` namespace)
- OpenShift GitOps (optional) watching `my-app-gitops`

Verify the operator-installed Tasks:

```bash
oc get task -n openshift-pipelines | egrep 'git-clone|buildah|git-cli'
```

OpenShift Pipelines 1.22+ no longer exposes `ClusterTask`. This pipeline uses the **cluster resolver** to reference `git-clone`, `buildah`, and `git-cli` from `openshift-pipelines`. You only deploy the custom Task and Pipeline from this repo into your **application namespace** (e.g. `default` or `my-app-ci`).

For a simple CRC lab without Kueue, disable the Tekton scheduler so PipelineRuns are not held in `PipelineRunPending`:

```bash
oc patch tektonscheduler scheduler -n openshift-pipelines --type=merge -p '{"spec":{"disabled":true}}'
```

## Setup and run

Follow these steps in order.

### 1. Create a namespace

```bash
oc new-project my-app-ci   # or use an existing namespace
```

### 2. Deploy the pipeline definitions

Apply the custom Task and Pipeline **before** creating a PipelineRun:

```bash
oc apply -k .
```

This installs **only** what this repo owns:

- `tasks/gitops-change-image.yaml` — custom Task that patches the deployment manifest
- `pipelines/build-gitops-pipeline.yaml` — `build-and-gitops` Pipeline (uses cluster resolver for operator Tasks)

`git-clone`, `buildah`, and `git-cli` are **not** applied from this repo — they come from the OpenShift Pipelines operator in `openshift-pipelines`.

Verify the resources in your **application namespace**:

```bash
tkn task list          # expect: gitops-change-image
tkn pipeline list      # expect: build-and-gitops
oc get task -n openshift-pipelines | egrep 'git-clone|buildah|git-cli'
```

### 3. Create secrets

#### Git credentials (required for pushing to GitOps repo)

The `git-cli` task expects a secret with `.gitconfig` and `.git-credentials` keys — not `kubernetes.io/basic-auth`.

```bash
GITHUB_USER=<github-username>
GITHUB_TOKEN=<github-personal-access-token>

oc create secret generic git-credentials \
  --from-literal=.gitconfig='[credential "https://github.com"]
helper = store
' \
  --from-literal=.git-credentials="https://${GITHUB_USER}:${GITHUB_TOKEN}@github.com"

oc secrets link pipeline git-credentials
```

The token needs **write** access to `my-app-gitops`. Public clones of `my-app` and `my-app-gitops` do not use this secret.

If you already created the secret with the wrong format, delete and recreate it:

```bash
oc delete secret git-credentials
# then run the create commands above
```

#### Quay registry credentials (required)

```bash
oc create secret docker-registry docker-credentials \
  --docker-server=quay.io \
  --docker-username=<quay-username> \
  --docker-password=<quay-token>

oc secrets link pipeline docker-credentials
```

Use a Quay robot account or personal access token with push permission to the repository.

### 4. Run the pipeline

With the Task, Pipeline, and secrets in place, start a PipelineRun:

```bash
oc create -f pipelineruns/pipeline-run.yaml

# Follow logs for the most recent PipelineRun
tkn pipelinerun logs -f --last

# Or use the generated name directly (from: tkn pipelinerun list)
tkn pipelinerun logs -f build-and-gitops-xxxxx
```

Or start interactively:

```bash
tkn pipeline start build-and-gitops \
  -p image=quay.io/carlos-salinas/my-app \
  -w name=shared-workspace,volumeClaimTemplateFile=pvc.yaml \
  -w name=git-credentials,secret=git-credentials \
  -w name=docker-credentials,secret=docker-credentials \
  --showlog
```

## Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `app-repo-url` | `https://github.com/carlos-salinas/my-app` | Application source repo |
| `app-repo-revision` | `master` | Application branch or tag |
| `gitops-repo-url` | `https://github.com/carlos-salinas/my-app-gitops` | GitOps repo |
| `gitops-repo-revision` | `main` | GitOps branch |
| `image` | *(required)* | Quay repository without tag (e.g. `quay.io/carlos-salinas/my-app`); tag is the source commit SHA |
| `tls-verify` | `true` | Set to `false` only for registries with self-signed TLS |
| `deployment-file` | `bgd/base/deploy.yaml` | Manifest to patch in the GitOps repo |

The built image is tagged with the application commit SHA and written to GitOps as `image@digest` for immutable deployments.

## Troubleshooting

### `tkn taskrun list` is empty but PipelineRun shows Running

Check whether Tekton created a `CustomRun` instead of a `TaskRun`:

```bash
oc get customrun,taskrun -n default | grep build-and-gitops
```

If you see a `CustomRun` with `kind: ClusterTask` and no task pod, the pipeline is using the deprecated `ClusterTask` API. Re-apply this repo — the pipeline must use the **cluster resolver** (see `pipelines/build-gitops-pipeline.yaml`).

### `Waiting indefinitely...` in logs

That message comes from the **affinity-assistant** pod, not from `git-clone`. It means Tekton is waiting for a task pod that never started. Delete the stuck run, install catalog Tasks, re-apply the pipeline, and try again:

```bash
oc delete pipelinerun build-and-gitops-x9pjv -n default
oc delete pipeline build-and-gitops -n default
oc apply -k .
oc create -f pipelineruns/pipeline-run.yaml
tkn taskrun list -n default
tkn pipelinerun logs --last
```

### PipelineRun stuck in `PipelineRunPending`

**tekton-kueue** sets `spec.status: PipelineRunPending` on every PipelineRun and waits for Kueue to admit the workload before Tekton can start. On a CRC lab without a running Kueue controller, runs stay pending forever.

Disable the scheduler operand (the webhook lives in **`openshift-pipelines`**, not `tekton-kueue`):

```bash
oc patch tektonscheduler scheduler -n openshift-pipelines --type=merge -p '{"spec":{"disabled":true}}'
oc delete pipelinerun --all
oc delete workload --all
oc create -f pipelineruns/pipeline-run.yaml
```

Re-enable when you need Kueue again:

```bash
oc patch tektonscheduler scheduler -n openshift-pipelines --type=merge -p '{"spec":{"disabled":false}}'
```

### `InternalError` / `FinalizerUpdateFailed` on PipelineRun

If you see concurrent update errors from `kueue-plr` and `pipelinerun-controller`, tekton-kueue and the Tekton controller are racing on the same object. Disable the scheduler (above), delete the stuck run, and retry.

### `/workspace/output/.git: Permission denied` on git-clone

OpenShift assigns a namespace-specific UID/GID range. The PipelineRun must set a matching `fsGroup`, and old PVCs from failed runs should be deleted.

1. **Delete old PVCs** (they may be root-owned from earlier runs):

```bash
oc delete pipelinerun --all
oc delete pvc -l tekton.dev/pipelineRun
```

2. **Set `fsGroup` to your namespace supplemental group**:

```bash
FS_GROUP=$(oc get namespace default -o jsonpath='{.metadata.annotations.openshift\.io/sa\.scc\.supplemental-groups}' | tr ',' '\n' | head -1 | cut -d/ -f1)
echo "fsGroup for this namespace: ${FS_GROUP}"
```

Edit `pipelineruns/pipeline-run.yaml` and set `spec.taskRunTemplate.podTemplate.securityContext.fsGroup` to that value (default example uses `1000000000` for CRC). The PipelineRun must be **`tekton.dev/v1`** — `v1beta1` PipelineRuns may drop `podTemplate` on admission.

3. **Re-apply and run**:

```bash
oc apply -k .
oc create -f pipelineruns/pipeline-run.yaml
tkn pipelinerun logs --last
```

The operator's `git-clone` Task in `openshift-pipelines` is already configured for OpenShift; this pipeline reaches it via the cluster resolver.

### `fatal: not a git repository` on `push-gitops`

The operator `git-cli` Task defaults `DELETE_EXISTING` to `"true"`, which wipes the shared workspace (including `.git`) before running `GIT_SCRIPT`. The pipeline sets `DELETE_EXISTING: "false"` on the `push-gitops` step so the GitOps clone from the previous task is preserved.

If you see `error: pathspec 'main' did not match any file(s) known to git`, the `git-clone` task left the repo in **detached HEAD** (no local branch). The `push-gitops` script uses `git checkout -B` to create the branch from the current tree before commit/push. Re-apply and re-run:

```bash
oc apply -k .
oc create -f pipelineruns/pipeline-run.yaml
```

### View logs without `tkn customrun logs`

Your `tkn` version may not include `customrun logs`. Use:

```bash
tkn pipelinerun logs --last
tkn taskrun logs <taskrun-name> -f
oc logs -n default -l tekton.dev/pipelineRun=<pipelinerun-name> --all-containers
```
