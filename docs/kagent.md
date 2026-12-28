# kagent 1.0 + Agent Substrate

**Status (2026-12-21): installed, run-validated, and self-syncing.**
The cluster runs k3s `v1.37.4+k3s1` (hopped from 1.37.3, see
[upgrade.md](upgrade.md)) and Longhorn `1.13.1`, and
`podcertificaterequests` / `clustertrustbundles` are live at
`certificates.k8s.io/v1`. The waves were synced by hand through the install
(2026-12-18 → 12-20), everything below is run-validated against the live
cluster, and since the setup phase ended the Applications auto-sync like the
rest of the cluster — **the merge is the apply**. Two keep prune off on
purpose (see `gitops/addons/kagent/`): the CRD Applications, because pruning
a CRD deletes every custom resource of that type, and `kagent-postgres`,
because its path owns the PVC that is the coach's session memory — the same
posture as the longhorn Application.

This installs kagent `1.0.1` and Agent Substrate `1.0.0` with GitOps, and runs
the [`kagent-coach`](https://github.com/adamgordonbell/kagent-coach) app on top,
ported from kagent 0.10.x (`kagent.dev/v1alpha2`, Pulumi) to 1.0
(`api.kagent.dev/v1alpha3`, plain YAML).

## Why 1.0, and what Substrate adds

kagent 1.0 runs every agent as a Substrate **Actor**: a sandboxed worker that
can suspend to a snapshot when idle and resume on demand. The 0.10.x line ran
agents as ordinary Deployments. Substrate is also the reason for the version
floor — its components authenticate each other with `PodCertificateRequest` and
`ClusterTrustBundle`, GA at `certificates.k8s.io/v1` in **Kubernetes 1.37**, and
its pods project those volume sources directly. On 1.36 the API server rejects
them (`unknown field "podCertificate"`), so there is no partial or degraded way
to install this early.

kagent itself stays an orchestrator: the model is any **OpenAI-compatible
endpoint** wired through a `ModelConfig` (`baseUrl`, `apiKey`, model string).
**The chosen backend is the OpenCode Go endpoint**
(`https://opencode.ai/inference/go/openai/v1`, an `oc_sk_…` Console key),
verified from outside the harness with a plain key-only curl on 2026-12-16.
Design around four properties:

- The Secret is provider-neutral (`kagent-model` / `MODEL_API_KEY`), so a
  later switch — OpenRouter, or OpenCode's pay-as-you-go base — is a
  ModelConfig edit, never a secret rename.
- Use the **Go catalog** (live list at `https://opencode.ai/inference/go/v1/models`);
  free-tier chat models 403 from outside OpenCode.
- The allowance is **shared with solo coding**: rolling 5-hour (20 % of
  monthly), weekly (50 %) and monthly windows. The coach's daily turn and any
  manual chat consume it; `GET /inference/go/v1/usage` with the same key
  self-throttles if that ever matters.
- The two headers Go asks for ride `defaultHeaders`:
  `X-Opencode-Session: dramble-kagent-coach` (stable routing + prompt caching;
  the curl proved it is optimization, not a gate) and a best-effort
  `User-Agent: kagent/1.0`.

### Switching the model backend

The Secret never changes identity (`kagent-model` / `MODEL_API_KEY`), so a
switch is a re-seal plus a `ModelConfig` edit. **Re-seal with `--model-only`** —
a plain re-run of `setup-kagent-secrets.sh` would regenerate the RustFS keys
and break snapshot authentication until rustfs, `atelet` and the Substrate API
server are all restarted.

**To OpenRouter** (the scale-out fallback):

```bash
install -m 600 <openrouter-key-file> ~/.kube/kagent/model-api-key
./scripts/setup-kagent-secrets.sh --model-only
```

then edit `cluster/kagent/coach/modelconfig.yaml` and the `providers.openAI`
block in `cluster/kagent/values/kagent.yaml`:

```yaml
model: z-ai/glm-5.3-flash          # OpenRouter uses vendor-prefixed slugs
openAI:
  baseUrl: https://openrouter.ai/api/v1
defaultHeaders:
  X-Title: kagent-coach            # OpenRouter's identify-your-app header
```

The two OpenCode headers are simply dropped. Commit, let Argo sync, and the
kagent controller picks the new ModelConfig up on its next reconcile.

**To OpenCode pay-as-you-go**: same `--model-only` re-seal (the same `oc_sk_…`
key works), base URL `https://opencode.ai/inference/openai/v1`, funded by
workspace credit rather than the Go allowance.
No LLM runs on the cluster, and nothing here uses the Coral Edge TPU — it can
only execute fully INT8-quantized, Edge-TPU-compiled TFLite CNNs, and kagent has
no Coral provider.

## Layout

| Path | What it is |
|---|---|
| `cluster/kagent/prereqs/` | Namespaces, RustFS + bucket-init, the four DB connection-string Secrets |
| `cluster/kagent/postgres/` | The shared PostgreSQL (from kagent's bundled manifest) |
| `cluster/kagent/sql/` | Role/schema setup scripts; applied by `scripts/setup-kagent-database.sh`, not by Argo CD |
| `cluster/kagent/values/` | Helm values, one file per chart release |
| `cluster/kagent/coach/` | The coach: agent resources in `kagent`, workload in `coach` |
| `gitops/addons/kagent/` | Eight Application manifests, sync waves -4 … 2 (auto-syncing; CRDs and postgres keep prune off) |
| `gitops/projects/kagent.yaml` | A dedicated AppProject (see below) |
| `scripts/setup-kagent-{identity,secrets,database}.sh` | The three imperative steps Helm cannot do |

### Components and namespaces

| Namespace | Runs |
|---|---|
| `kagent` | kagent controller + UI, the shared PostgreSQL, and every Actor/worker |
| `ate-system` | Substrate API server, router, IdP, `atelet` DaemonSet, RustFS |
| `podcertificate-controller-system` | The controller signing all identities, and the CA pool Secrets |
| `coach` | The coach service (MCP tools + webhook), its morning CronJob, and the Telegram bot Deployment — every sender writes into the one session |

`ate.dev/api-access=true` on `kagent` is mandatory: Substrate's own
NetworkPolicies only admit API clients from labelled namespaces. The `coach`
namespace deliberately lacks it — the coach talks to kagent's A2A endpoint and
to PostgreSQL, not to the Substrate API.

### A separate AppProject

`gitops/projects/kagent.yaml` exists instead of widening `dramble`, because the
`substrate-atelet` chart ships a **ResourceQuota** (`atelet-critical-pods`),
which `dramble` blacklists, and because the charts come from two public OCI
registries that first-party Applications have no business pulling from. The
project is registered now (it permits nothing by itself); the Applications are
not. Its cluster-scoped whitelist was derived by rendering all four charts and
listing what they actually create — re-derive it after any chart bump.

## Secrets

| Secret | Namespace | Contents | Created by |
|---|---|---|---|
| `kagent-model` | `kagent` | `MODEL_API_KEY` | `setup-kagent-secrets.sh` → SealedSecret in git |
| `kagent-rustfs-credentials` | `ate-system` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | same, keys generated locally |
| `kagent-postgres-{owner,readwrite}`, `substrate-postgres-{owner,readwrite}` | `kagent`, `ate-system` | Connection strings **with no password** | committed plaintext, correctly |
| CA/JWT pools, `actor-id-ca-certs` | `podcertificate-controller-system`, `ate-system` | Signing keys | `setup-kagent-identity.sh`, never in git |
| `coach-db` | `coach` | Certificate-only connection strings | committed plaintext |

The four database Secrets are safe to commit because PostgreSQL only accepts
`hostssl … cert` logins: identity is the client certificate, not a password.
RustFS is the reason we run our own Deployment — the upstream chart injects its
keys with `value:`, so using the chart's RustFS would force credentials into a
values file in git. With `rustfs.enabled=false`, the control plane gets the same
keys through `objectStorePlugin.extraEnv` and `atelet` through
`objectStore.credentialsSecret`, all from the one SealedSecret.

## Storage and capacity

| Claim | Size | Class | Consumer |
|---|---|---|---|
| `kagent/kagent-postgresql` | 10 GiB | `longhorn` | kagent + Substrate schemas, coach database |
| `ate-system/rustfs-data` | 5 GiB | `longhorn` | Actor snapshots |

Both are RWO with `strategy: Recreate`. They replicate to the four Pi storage
nodes like every other volume; **nothing** goes on kube5's USB boot disk beyond
what Longhorn already schedules there (it is `usb-boot`-tagged and scheduling is
disabled), and nothing touches `md127`. Substrate 1.0.0 creates no StatefulSets
of its own — the six Valkey claims a 0.x install would have added are gone.

CPU/memory: the controller asks for 100m/256Mi, PostgreSQL 250m/256Mi, RustFS
50m/256Mi, plus the Substrate control plane and one privileged `atelet` per
agent node. Actors are scheduled by Substrate onto WorkerPools, so they can land
on any schedulable node; the control plane is tainted `NoSchedule`. kube5's `md127` is
recovered and scrubbed clean ([kube5-nas.md](kube5-nas.md)), but the rule
stands in spirit: **do not install while the array is under heavy I/O** — a
monthly `mdcheck` burst or a large sync competes with a suspended/resuming
actor for the same disk.

## Install (only after the 1.37 hop)

Prerequisites on the workstation: `kubectl`, `helm`, `jq`, `openssl`,
`kubeseal`, and the `kubectl-ate` plugin from the Substrate v1.0.0 release.
Confirm the floor first:

```bash
export KUBECONFIG=~/.kube/config-dramble-k3s
kubectl get nodes    # all v1.37.3+k3s1
kubectl api-resources --api-group=certificates.k8s.io
# must list clustertrustbundles and podcertificaterequests at v1
```

1. **Identity pools** (before any Substrate release; pods mount these Secrets):

   ```bash
   ./scripts/setup-kagent-identity.sh
   ```

2. **The two SealedSecrets**, then commit them. Step 1 already created the
   namespaces, which matters: the sealed-secrets controller cannot unseal into a
   namespace that does not exist, and a stuck SealedSecret would fail
   `scripts/verify-docs.sh` check 6.

   ```bash
   export MODEL_API_KEY=oc_sk-...          # or ~/.kube/kagent/model-api-key, mode 600
   ./scripts/setup-kagent-secrets.sh
   git add cluster/secrets/sealed/kagent-*.yaml
   ```

   Then **apply them by hand** — no Argo Application manages
   `cluster/secrets/sealed/`; that is this repo's pattern for every sealed
   payload (the bootstrap script does the same on rebuild, and the
   sealed-secrets Application only syncs the controller itself). The
   controller unseals any SealedSecret regardless of who applied it:

   ```bash
   kubectl apply -f cluster/secrets/sealed/kagent-model.yaml
   kubectl apply -f cluster/secrets/sealed/kagent-rustfs-credentials.yaml
   kubectl -n kagent get secret kagent-model
   kubectl -n ate-system get secret kagent-rustfs-credentials
   ```

3. **Register the Applications** *(executed 2026-12-18)*: the eight lines at
   the bottom of `gitops/kustomization.yaml` are uncommented and merged; the
   root app creates the Applications.

4. **Watch the waves converge** *(the Applications auto-sync since
   2026-12-21; on a fresh rebuild expect out-of-order failures that retry
   and converge — the imperative steps between the gates still gate real
   readiness)*, reading each diff first:

   | Wave | Applications | Gate before continuing |
   |---|---|---|
   | -4 | `kagent-crds`, `substrate-crds` | `kubectl get crd | grep -E 'kagent.dev|ate.dev'` |
   | -3 | `kagent-prereqs`, `substrate-podcert` | RustFS and podcert pods Ready; bucket-init Job Complete |
   | -2 | `kagent-postgres` | `kubectl -n kagent rollout status deploy/kagent-postgresql` |
   | — | `./scripts/setup-kagent-database.sh` | every login reports `passwordless = t` |
   | -1 | `substrate-atelet` | `kubectl -n ate-system rollout status ds/atelet` |
   | 0 | `substrate` | API server and router Ready |
   | 1 | `kagent` | controller Ready, `kubectl get harness -n kagent` |
   | 2 | `kagent-coach` | see below |

5. **The coach** needs its image built for arm64 and pushed first; see
   `cluster/kagent/coach/README.md` and the source changes below.

## The coach image needs source changes

Porting the manifests is not enough. The coach was written against kagent
0.10.x, and three things it does no longer exist in 1.0. These are changes to
the **app source** — the fork at **`github.com/flakeman2/kagent-coach`**, not
this repository — and they are the remaining blocker for actually running it.
Ignore the fork's `infra/` (the Pulumi program these manifests replace) and
its `justfile` (a k3d local-demo harness); plain commands throughout:

| Change | Why | Where | Status |
|---|---|---|---|
| Speak the A2A 1.0 wire protocol, not just the version header | a2a-go v2 (shipped in 1.0.1) renamed the whole JSON-RPC surface to mirror its gRPC binding: method `SendMessage` (not `message/send`), role `ROLE_USER`, states `TASK_STATE_*`, flat parts with no `kind` field, and the result in a `{"task"/"message": …}` envelope. The v0 names are hard server-side errors (`METHOD_NOT_FOUND`, `INVALID_PARAMS`) | `coach/src/coach/a2a.py` | **done** — header in [kagent-coach#1](https://github.com/flakeman2/kagent-coach/pull/1), wire names in [kagent-coach#4](https://github.com/flakeman2/kagent-coach/pull/4); verified turn-by-turn against the live 1.0.1 controller |
| Resolve the session alias to a real Session UUID | 1.0 looks up an **existing** Session and validates `contextId` as a UUID; `athlete` is not one. The session is created once (UI or controller API) and its UUID lands in `COACH_SESSION` for both pod specs | `a2a.py` guard + `COACH_SESSION` in `deployment.yaml` / `cronjob-morning-checkin.yaml` | **done** — [kagent-coach#1](https://github.com/flakeman2/kagent-coach/pull/1) |
| Rewrite the `coach memory` reader | 0.10 queried table `event` as JSON for ADK compaction summaries. In 1.0.1 that is structurally impossible: the ADK session (tool calls, compaction summaries) lives in SQLite on the actor's `durableDir` **inside its sandbox** (`go/adk/pkg/session/local.go`), and the controller's SessionService exposes no event access — an upstream gap. What the controller does serve is the A2A projection of every turn over the gateway | `coach/src/coach/cli.py` + `a2a.py` | **done** — [kagent-coach#5](https://github.com/flakeman2/kagent-coach/pull/5): `ListTasks {contextId, includeArtifacts}` returns the two-way transcript (user message, state, timestamps, per-turn token usage, coach reply); `memory` prints it. Verified live; `KAGENT_DATABASE_URL` dropped |

The A2A **URL** is settled and already in the manifests:
`http://kagent-controller.kagent:8083/agents/kagent/coach` — 1.0 registers
`/agents/{namespace}/{name}` on controller port 8083, and the 0.x `/api/a2a/...`
prefix is gone.

Behaviour changes that **are** handled in this repository: `eventRetentionSize`
is omitted because v1alpha3 ties it to a separate tail-retention strategy that
requires `tokenThreshold`; runtime sizing moved to `config.runtimeDefaults`;
and `config.sessions.idleTtl` is raised from seven days to a year so the single
long-lived session is not expired out from under the coach.

### The repository seam

The coach is an **app repo**, the same pattern as Ephesus (the jekyll site)
and `blog-cms-api`: its fork owns the source, the tests and the image build;
this repository owns the manifests, the pinned image tag and this runbook.
Moving the app source in here was considered and rejected — the fork
relationship with `adamgordonbell/kagent-coach` is load-bearing while
kagent 1.0 is young (upstream's own Go source is how the port's ground
truth was established), and the CI toolchains differ (uv/pytest/ruff versus
kubeconform/gitleaks/actionlint).

```
github.com/flakeman2/kagent-coach (fork)         raspberry-pi-dramble
  coach/src  (app, ~1.3k lines)      ──image──▶  cluster/kagent/coach/*.yaml
  pytest + ruff + arm64 buildx                     (pins ghcr.io/flakeman2/
  port/kagent-1.0 branch                            kagent-coach:sha-<7>)
                                                   docs/kagent.md (this page)
```

The workflow when the app changes, mirroring the Ephesus flow in
[gitops.md](gitops.md#ci-gates):

1. Merge in the fork; its CI builds the ARM64 image and pushes it as
   `ghcr.io/flakeman2/kagent-coach:sha-<7>` (the fork ships no CI yet —
   that is the one open piece of the seam).
2. Open the bump PR here: update the image tag in
   `cluster/kagent/coach/deployment.yaml` (and the CronJob's, once the
   memory reader settles where that pod's image lives).
3. Argo CD syncs; the wave-2 gate applies.

Until the fork's CI exists, step 1 is the same
`docker buildx build --platform linux/arm64 -t ghcr.io/flakeman2/kagent-coach:sha-<7> --push .`
by hand that [blog-rebuild.md](blog-rebuild.md) documents for Ephesus.

## Verify

```bash
kubectl -n argocd get applications | grep -E 'kagent|substrate'
kubectl get pods -n kagent -n ate-system 2>/dev/null; kubectl get pods -n ate-system
kubectl get agents,agenttemplates,harnesses,modelconfigs -n kagent
kubectl -n kagent logs deploy/kagent-controller --tail=50
kubectl -n coach logs deploy/coach --tail=50
```

The UI is ClusterIP-only with `auth.mode: insecure`; reach it with
`kubectl -n kagent port-forward svc/kagent-ui 8080:80` and do not put an
IngressRoute in front of it without configuring authentication first.

## Network policy

k3s's embedded kube-router **enforces** NetworkPolicy here
([rebuild-writeup.md](rebuild-writeup.md) §7), so Substrate's nine policies and
our RustFS allow-list are real isolation, not comments. Two consequences:

- Any probe you add to a pod selected by one of those policies needs the node
  IPs (`192.168.0.44`, `.61`–.65) in its ingress allow-list, because kubelet
  probes source from the node. This is why our RustFS has no probes, matching
  upstream.
- **Follow-up, not done here:** the four new namespaces have no first-party
  namespace-wide default-deny policy of the kind described in
  [rebuild-writeup.md](rebuild-writeup.md) §7. Write them once the install is
  verified working, and allow `monitoring` if you want Substrate metrics
  scraped. Shipping untested deny rules with a first install is how you get a
  system that cannot be debugged.

## Backups and upgrades

- Add `kagent-postgresql` and `rustfs-data` to the Longhorn recurring backup
  jobs at install time — the kube5 NFS target exists and is verified
  ([kube5-nas.md](kube5-nas.md)). Both PVCs need the recurring-job group
  label; a fresh volume is not picked up automatically.
  The PostgreSQL volume holds every session and the coach's history; RustFS
  holds the snapshots actors resume from.
- Upgrading: bump the chart versions in `gitops/addons/kagent/`, re-render each
  chart with our values, re-derive the AppProject whitelist, and re-vendor
  `cluster/kagent/sql/00-*.sql` / `01-*.sql` if upstream changed them (their
  sha256s are in `cluster/kagent/README.md`). Re-running
  `setup-kagent-database.sh` after an upgrade is safe.
- Uninstalling: sync-delete in reverse wave order, then remove the CRD
  Applications. Deleting the CRDs deletes every Agent and Actor. The two PVCs
  and the Longhorn volumes survive; delete them explicitly if you mean it.

## Known-unverified

Closed live on 2026-12-20 (k3s 1.37.4 + kagent 1.0.1):

- The whole Substrate identity flow (pool issuance, `ate-api-authentication`
  issuer form, mTLS between components) — exercised end to end by session
  creation via the controller's gRPC API and a completed coaching turn.
- The coach end to end over A2A — verified turn-by-turn against the live
  controller: the v0 wire names fail with `METHOD_NOT_FOUND` /
  `INVALID_PARAMS`, and the A2A 1.0 wire names return `TASK_STATE_COMPLETED`
  with a coaching reply (the porting table above).
- gVisor sandboxing on arm64 Pi kernels (`ateworker-gvisor:v1.0.0`) — the
  session reached `RUNTIME_STATE_READY`, and its turns run through the
  `gvisor-default` sandbox on a Pi.

Still open:

- The coach's `ask_user` answer path — it fires only when a turn parks
  `TASK_STATE_INPUT_REQUIRED`, and no turn has yet; the hitl/v1 payload
  fields are carried over from 0.10.
- Resource sizing on 8 GiB nodes under real model traffic.

Platform lessons found live (kept as rules):

- **A one-shot TLS copy expires — the reloader is not optional.** Found live 2026-12-28: the
  coach's `tls-copy` init container installs 0600 copies of the PodCertificate-projected
  client identity once at pod start, but PodCertificates rotate **daily** and the kubelet
  refreshes only the projection — the copy is a snapshot. After the first 24 hours every DB
  connection from a long-lived coach pod failed (`ssl/tls alert certificate expired`), for
  five days. The morning check-ins kept delivering because their CronJob pods are fresh each
  run — the coach was coaching blind inside them, and anything logged interactively or by
  webhook was lost. Both long-lived coach Deployments now carry a `tls-reloader` sidecar
  (the postgres server already had one; the rule is: any pod that outlives the certificate
  lifetime needs one). Short-lived pods (the CronJob's) do not.

- **ARMv8.0 versus AL2023-based images** — found live, not predicted, on
  2026-12-18: the `rustfs-bucket-init` Job originally used
  `amazon/aws-cli:2.38.5`, and its Amazon-Linux-2023 glibc requires ARMv8.2
  with the crypto extensions (Graviton-class). The Pi 4 / CM4 Cortex-A72 is
  ARMv8.0, so the container died with `Fatal glibc error` before running a
  single command. It now uses `rclone/rclone:1.76.1` (static Go binary,
  first-class S3 backend), verified under arm64 emulation before committing.
  Rule: on this cluster, prefer musl- or static-based images; treat any
  Amazon-Linux image as Graviton-only.
- **The official postgres image's process control does not survive this
  cluster's k3s 1.37 runtime** — the consolidated lesson of wave -2's five
  crashes (2026-12-19), each isolated on real hardware with debug pods:
  the gosu root→postgres re-exec hangs (100% CPU, no fork, silent);
  postgres 18's new async-I/O subsystem deadlocks in `epoll_wait` with all
  processes parked forever (seccomp-independent — it only escapes under qemu
  emulation, which is why local docker testing missed it); and `pg_ctl`
  signalling its own temp server returns `Permission denied` on both PG17 and
  PG18. The SQL engine itself runs perfectly throughout — it is specifically
  the image entrypoint's orchestration that dies. The manifest therefore
  removes all of it: `postgres:17-alpine` (predates the AIO rework), a
  one-shot `pg-init` init container runs `initdb` once into the volume, and
  the main container execs `postgres` as PID 1 — no entrypoint, no gosu, no
  pg_ctl, no temp server. Kubernetes is the supervisor; kubelet's SIGTERM is
  the postmaster's native fast-shutdown. `setup-kagent-database.sh` now
  creates the `kagent` database itself (the entrypath used to). Rules: run
  server containers as their service uid; never rely on image entrypoints
  that orchestrate processes (gosu/pg_ctl) on this runtime; distrust a
  clean qemu-emulated test — it can pass where real hardware fails.
- **Postgres cannot read `podCertificate` projections directly** — also found
  live, 2026-12-18 (wave -2): the projected credential bundle is
  `root:<postgres-group> 0640`, and postgres refuses a private key with any
  group or world bits no matter who can read it. The manifest now installs
  `0600` copies via a one-shot `tls-bootstrap` init container (which must run
  before the server — the sidecar starts concurrently, so it cannot own the
  first copy), and the `tls-reloader` sidecar refreshes the copies whenever
  the projected files rotate, then reloads the server. Verified by
  reproducing the `could not load server certificate file` FATAL under arm64
  emulation with the exact projected-file mode before writing the fix.
