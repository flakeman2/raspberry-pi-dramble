# kagent-coach on kagent 1.0.1

Plain Kubernetes manifests for the coach, using `api.kagent.dev/v1alpha3`.
Agent-side resources are in `kagent`; the coach workload and its data are in `coach`.

## Files

| File | Contents |
| --- | --- |
| `serviceaccount.yaml` | The `coach` ServiceAccount both pod specs run as. substrate-podcert issues `coach_user` certificates only to `coach/coach`, so this is load-bearing. |
| `modelconfig.yaml` | `coach-model`, the OpenCode Go OpenAI-compatible model and its separately managed API-key Secret reference. |
| `remotemcpserver.yaml` | `coach-tools`, pointing at the coach streamable-HTTP MCP endpoint. |
| `harness.yaml` | The kagent runtime, sliding-window compaction, its verbatim summarizer prompt, and Substrate placement. |
| `agenttemplate.yaml` | The coach description, verbatim system prompt, model reference, and nine selected MCP tools. |
| `agent.yaml` | Joins the `coach` AgentTemplate to the `coach` Harness. |
| `configmap-events.yaml` | Verbatim `prompts/events/*.md`, mounted at `/prompts/events`. |
| `configmap-workspace-seed.yaml` | Verbatim `workspace/*.md`, mounted at `/seed`. |
| `secret-coach-db.yaml` | The two mTLS PostgreSQL URLs. It contains no password or private key; `podCertificate` supplies the private key to each pod. It is a Secret only to preserve the app's `envFrom` interface, so no duplicate example file is needed. |
| `deployment.yaml` | The one-replica MCP/webhook server, probes, resources, environment, ConfigMaps, and certificate projections. |
| `service.yaml` | The `coach:8080` Service used by `RemoteMCPServer`. |
| `cronjob-morning-checkin.yaml` | The 06:30 America/Denver check-in, with retries disabled to avoid duplicate posts. |

There is deliberately no `configmap-prompts.yaml`: `AgentTemplate` supports a ConfigMap-backed system prompt, but `Harness` has no ConfigMap-backed summarizer prompt field. Both prompts are inline block scalars so each has exactly one readable, verbatim copy.

## Required before applying

- kagent **1.0.1**, its CRDs, and Agent Substrate must be installed.
- A Substrate `WorkerPool` named `kagent-default` must exist in `kagent`, and `s3://ate-snapshots/kagent/` must be usable for snapshots. These are the 1.0.1 chart defaults; adjust `harness.yaml` if the installation overrides them. The chart does not create that WorkerPool unless `substrateWorkerPool.create=true`.
- Secret `kagent-model` must exist in `kagent` with key `MODEL_API_KEY`. It is intentionally not managed here.
- The PodCertificate and ServiceDNS certificate infrastructure must support the two requested signers, and the live ClusterTrustBundle labeled `podcert.ate.dev/canarying=live` must exist.
- PostgreSQL must map the pod certificate to `coach_user`. Create database `coach` before starting the workload and grant `coach_user` enough access there for the app's schema migrations. The app also connects to database `kagent` during startup and for read-only `coach memory` access, so grant the necessary connect/read access there without owner rights.
- Image `ghcr.io/flakeman2/kagent-coach:sha-0b2e2f6` (built by the fork's CI, the seam in docs/kagent.md) speaks the A2A 1.0 wire protocol — `SendMessage`, `ROLE_USER`, flat parts, `TASK_STATE_*` — verified live against the 1.0.1 controller; docs/kagent.md tracks what remains open.

The `coach` namespace is **not** created here: it lives in
`cluster/kagent/prereqs/namespace.yaml` alongside the other three, so two
Applications never fight over the same object.

## Apply order

Normally this directory is applied by the `kagent-coach` Application
(`gitops/addons/kagent/07-coach.yaml`). By hand, from this directory:

```bash
kubectl apply -f serviceaccount.yaml
kubectl apply -f configmap-events.yaml -f configmap-workspace-seed.yaml -f secret-coach-db.yaml
kubectl apply -f deployment.yaml -f service.yaml
kubectl -n coach rollout status deployment/coach

kubectl apply -f modelconfig.yaml -f remotemcpserver.yaml
kubectl apply -f harness.yaml -f agenttemplate.yaml
kubectl apply -f agent.yaml
kubectl -n kagent wait --for=condition=Ready agent/coach --timeout=10m

# Resolve the Session compatibility note below before enabling scheduled sends.
kubectl apply -f cronjob-morning-checkin.yaml
```

## Open items and 1.0 behavior changes

- **A2A URL verified:** 1.0.1 registers HTTP JSON-RPC at `/agents/{namespace}/{name}` on controller port 8083. `COACH_A2A_URL` is therefore `http://kagent-controller.kagent:8083/agents/kagent/coach`, not the 0.x `/api/a2a/...` path. No live request was made.
- **A2A client compatibility not verified:** 1.0.1 requires `A2A-Version: 1.0`. The supplied 0.10 app source does not set that header and uses the old client/response shapes. The separately built `v1.0.0` image must address this; changing the URL alone is insufficient. TODO comments mark both pod specs.
- **Session alias not verified:** `COACH_SESSION=athlete` is retained as requested, but 1.0.1 looks up an existing Session and validates its `contextId` as a UUID. The old source sends `athlete` verbatim and cannot create that Session. Unless the new image implements an alias-to-UUID mapping, create the long-lived Session first and put its returned UUID in both `deployment.yaml` and `cronjob-morning-checkin.yaml`.
- **`coach memory` needs an app migration:** the 0.10 source queries table `event` for ADK compaction records. The 1.0.1 core migration creates `session_task_event` instead, with a different key and payload layout. `KAGENT_DATABASE_URL` is supplied as requested, but the separately built image must replace that reader before this mode can work.
- **Retention cannot be copied literally:** 0.10 used `eventRetentionSize: 12` with sliding-window compaction. In v1alpha3 that field belongs to the separate tail-retention strategy, and admission requires `tokenThreshold` whenever it is set. The manifests preserve `compactionInterval: 10` and `overlapSize: 2` but omit retention rather than inventing a threshold and enabling another strategy. To restore tail retention, choose a threshold and set both `tokenThreshold` and `eventRetentionSize: 12` in `harness.yaml`.
- **Per-agent runtime sizing has no v1alpha3 equivalent:** the old 100m/300Mi requests and 2 CPU/640Mi limits are not present because neither `Agent` nor `Harness` has a resources field. They are carried instead by `config.runtimeDefaults` (`cpu: "2"`, `memory: 640Mi`) in `cluster/kagent/values/kagent.yaml`, which is installation-wide.
- **Session lifetime is installation-wide:** the 1.0.1 chart default `config.sessions.idleTtl` is `604800s` (seven days), which would silently discard the coach's memory. `cluster/kagent/values/kagent.yaml` sets `31536000s` (one year) rather than `0s`, because upstream does not document zero as "never expires".

## Validation performed

- All resources parse, and pass `kubeconform -strict` against the Kubernetes **1.37** schemas — 1.37 is required for the `podCertificate` and `clusterTrustBundle` volume sources these pods use. The five kagent CRs are validated against the CRD schemas vendored in `cluster/kagent/schemas/` (filenames lowercase the kind, because kubeconform lowercases `{{.ResourceKind}}` in `-schema-location` templates).
- CI repeats both checks: `scripts/render-kagent-charts.sh` renders the charts from the Argo CD Application definitions, and the "kubeconform (kagent, against the 1.37 schemas it targets)" job validates this directory plus those renders.
- Parsed prompt and ConfigMap values were compared byte-for-byte with the original Markdown files, and both database URLs were checked against the requested values.
- No cluster-side admission or runtime test was performed; CRD CEL rules and environment prerequisites still need a real 1.0.1 installation for end-to-end confirmation.
