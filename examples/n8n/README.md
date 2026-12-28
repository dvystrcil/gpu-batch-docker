# n8n workflows for the batch lane

> **reference: assumes Kubernetes + NFS.** This is how one homelab runs it, published for the design. It is not a
> supported install path, and it won't run as imported. To use the images without a cluster, see
> [Using the batch tools yourself](../../docs/using-the-batch-tools.md).

These four [n8n](https://n8n.io) workflows chain batch Jobs (a FreeCAD export, then a Blender render) and post **one**
comment on a GitHub issue when the chain ends, whether it worked or not.

| File | Workflow | What it does |
|---|---|---|
| `gpu_batch_chain_vt350_refresh.json` | GPU Batch Chain — vt350-refresh | three FreeCAD steps in a row: derive, sweep, area |
| `gpu_batch_chain_vt350_render.json` | GPU Batch Chain — vt350-render | FreeCAD export, then a Blender render |
| `gpu_batch_step_subworkflow.json` | SUB: GPU Batch Step | runs one step: creates the Job, polls it, reads its result |
| `gpu_batch_completion.json` | GPU Batch — Completion | turns a result into a GitHub comment; also called directly by single Jobs |

## How a chain runs

```mermaid
sequenceDiagram
  participant S as Submitter
  participant C as Chain
  participant B as SUB: GPU Batch Step
  participant K as Kubernetes
  participant R as Completion
  S->>S: write each step's job folder to NFS
  S->>C: POST chain_id, token, notify
  C-->>S: 202
  loop each step, until one fails
    C->>B: start, with this run's resume URL
    C->>C: Wait (resume on webhook)
    B->>K: create Job from a suspended CronJob
    B->>K: poll every 90 s, then read the log tail
    B->>C: POST the result to the resume URL
  end
  C->>R: one report (sub-workflow call)
  R->>R: comment on the GitHub issue
```

## The ideas worth copying

- **A step is a sub-workflow.** Creating, polling and reading a Job is written once, and each chain only lists its steps.
- **The chain waits on a webhook, not on the sub-workflow.** With n8n's "wait for sub-workflow" option, a parent can
  stay `waiting` forever if the child finishes at the wrong moment
  ([n8n-io/n8n#44762](https://github.com/n8n-io/n8n/issues/44762)). Here the chain starts the step without waiting, then
  parks on a Wait node, and the step POSTs its result to the chain's resume URL. The Wait also has a time limit, so a
  step that never answers becomes a reported failure.
- **A completed Job is not a successful step.** The runner exits 0 once its result is *delivered*. The step reads the
  `GPU-BATCH-STATUS` line at the end of the pod log to learn what the result was.
- **n8n stores no Kubernetes credential for starting Jobs.** The submitter mints a short-lived ServiceAccount token for
  each run and sends it with the request. It does end up in n8n's saved execution data, so keep its lifetime short.
- **The completion webhook checks who is calling.** A Job sends its own ServiceAccount token, and the workflow asks the
  API server about it (a `TokenReview`, with an audience and an allowlist) before it does anything else.

## What you need

- **Kubernetes**, with suspended CronJobs named `freecad-sweep` and `blender-render` in a `gpu-batch` namespace. Each is
  a Job template. The real ones, with the RBAC, are in [dvystrcil/gpu-batch](https://github.com/dvystrcil/gpu-batch).
- **An NFS share** mounted in the Jobs as `/work`. The submitter writes `/work/<job name>/spec.json` for every step
  before it calls the chain. n8n itself never reads the share.
- **The custom node `CUSTOM.kubernetesBatch`**, from
  [dvystrcil/n8n-nodes-k8s](https://github.com/dvystrcil/n8n-nodes-k8s). Its README covers installing it.
- **A submitter.** The original is a private script. It writes the job folders, mints the token and sends this:

  ```json
  {"chain_id": "render-20261227", "token": "<ServiceAccount token>", "notify": "YOUR_GITHUB_OWNER/<repo>#<issue>",
   "deadlines": {"export": 3600, "render": 3600}}
  ```

  `notify` and `deadlines` are optional. The job names are `<chain_id>-<step>`.
- **A sub-workflow that returns a GitHub token** as `{"token": "..."}`. It isn't included.
- **For the caller check:** n8n's own ServiceAccount token in `N8N_K8S_TOKEN`, permission to `create` `tokenreviews`,
  `N8N_BLOCK_ENV_ACCESS_IN_NODE=false`, and `NODE_EXTRA_CA_CERTS` pointing at the cluster CA. Setting
  `N8N_BLOCK_ENV_ACCESS_IN_NODE=false` lets **every** workflow on that n8n read its environment variables.

## What to replace

| Placeholder | Replace it with |
|---|---|
| `YOUR_GITHUB_OWNER` | your GitHub user or organisation. Comments go only to its repositories |
| `http://n8n.internal.example` | the address where n8n can reach itself, used for the resume URL |
| `REPLACE_WITH_HTTPHEADERAUTH_CREDENTIAL_ID` | your header-auth credential, which protects the chain webhooks |
| `REPLACE_WITH_KUBERNETESTOKENAPI_CREDENTIAL_ID` | your credential for the custom node |
| `REPLACE_WITH_ID_OF_SUB_GPU_BATCH_STEP` | the ID n8n gives that workflow on import |
| `REPLACE_WITH_ID_OF_GPU_BATCH_COMPLETION` | the ID n8n gives that workflow on import |
| `REPLACE_WITH_ID_OF_GET_GITHUB_TOKEN_WORKFLOW` | the ID of your GitHub-token sub-workflow |

Also check `ALLOWED_CALLERS` in *Check Caller Token*, and the result path `/mnt/nfs/gpu-batch` that the comments show.

## Where these files come from

They are generated. The working copies live in a private repository, and a script there swaps hostnames, credential IDs
and links to private issues for placeholders ("a private issue" in a code comment is one of those). Don't edit them
here: the next export overwrites the change. The export is run by hand, so they can lag behind the running versions.
Last export: 2026-12-27.

Licensed [MIT](../../LICENSE), like the rest of this repository.
