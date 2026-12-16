# kagent 1.0 + Agent Substrate

Staged, **not deployed**. Read [../../docs/kagent.md](../../docs/kagent.md) first:
the Applications are not registered in `gitops/kustomization.yaml`, and cannot be
synced before the cluster is on Kubernetes 1.37.

| Directory | Applied by | Contents |
|---|---|---|
| `prereqs/` | `kagent-prereqs` | Four namespaces, RustFS + bucket-init Job, four certificate-only DB connection-string Secrets |
| `postgres/` | `kagent-postgres` | The shared PostgreSQL (kagent's bundled manifest, adapted) |
| `coach/` | `kagent-coach` | Agent, AgentTemplate, Harness, ModelConfig, RemoteMCPServer, and the coach workload |
| `values/` | the Helm Applications | One values file per chart release; not manifests |
| `sql/` | `scripts/setup-kagent-database.sh` | Role/schema setup, run over the database pod's socket |
| `schemas/` | CI | kagent CRD schemas as JSON, so `kubeconform` really validates the coach's CRs |

## Provenance

Charts, pinned by version in `gitops/addons/kagent/`; the OCI digests below are
what those versions resolved to on 2026-12-06, recorded for the same reason the
Longhorn manifest is vendored — tags are movable, digests are not. Re-record
them after a version bump with `scripts/render-kagent-charts.sh`.

| Chart | OCI digest |
|---|---|
| `ghcr.io/kagent-dev/kagent/helm/kagent-crds:1.0.1` | `sha256:6fda1c3d10ebc67b7e38dc8361700aebbe5ee73fcc205c5fd2cc2de9e1b85eeb` |
| `ghcr.io/kagent-dev/kagent/helm/kagent:1.0.1` | `sha256:1c491dde742b91acd8056786177279d3ba8d61fc2c314f6dce66d00ea4bfe9c1` |
| `ghcr.io/kagent-dev/substrate/helm/substrate-atelet:1.0.0` | `sha256:d1f92b24afe45c34b87f56446fb450f46c3e13869951df475867c7096ddf403f` |
| `ghcr.io/kagent-dev/substrate/helm/substrate-crds:1.0.0` | `sha256:2d1b331c4774dcb88d2d5ebcb017b294a43b4bfb5abeca719534bbc73c14c8d4` |
| `ghcr.io/kagent-dev/substrate/helm/substrate-podcert:1.0.0` | `sha256:b21ec973ad28c9a417ce7167269bdf403a338ce96ff72cd422b5da987f9247cd` |
| `ghcr.io/kagent-dev/substrate/helm/substrate:1.0.0` | `sha256:2098ad8f79e8d00ffe5647286745ed1bf65531ce0b930175d83c8645345ac546` |

`postgres/postgres.yaml` and `prereqs/rustfs.yaml` are adapted from kagent
`v1.0.1` (`go/core/pkg/install/bundled_postgres.yaml`) and the Substrate
`v1.0.0` chart (`templates/rustfs.yaml`) respectively; each file's header lists
its changes. The RustFS and aws-cli images keep the chart's own digest pins.

SQL setup scripts are **verbatim** upstream copies, so the hashes below should
match upstream exactly. `02-coach-setup.sql` is ours.

| File | Source | sha256 |
|---|---|---|
| `00-kagent-setup.sql` | kagent-dev/kagent, tag `v1.0.1`, `go/core/pkg/postgressetup/setup.sql` | `ed02e38bd6ae05c6ac9b374610d3728bdb9c8749e238e358b92a146cd1184f59` |
| `01-substrate-setup.sql` | kagent-dev/substrate, tag `v1.0.0`, `pkg/postgressetup/setup.sql` | `609aa9900dcee152a9e8cc75b9fd6ec57f37e70ed9dfd73c820cf2e2bf310a09` |

`schemas/` holds the `api.kagent.dev/v1alpha3` openAPIV3Schema of the five CRDs
the coach uses, extracted from the `kagent-crds` 1.0.1 chart. Filenames
lowercase the kind because kubeconform lowercases `{{.ResourceKind}}` when
expanding `-schema-location`.
