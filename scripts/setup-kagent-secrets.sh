#!/usr/bin/env bash
# Build the two SealedSecrets kagent 1.0 needs, without printing or committing
# any plaintext credential.
#
#   export KUBECONFIG=~/.kube/config-dramble-k3s
#   export MODEL_API_KEY=oc_sk-...          # or use the file below
#   ./scripts/setup-kagent-secrets.sh                # first run: both secrets
#   ./scripts/setup-kagent-secrets.sh --model-only   # provider switch: keep RustFS
#
#   kagent-model          kagent/MODEL_API_KEY      the model backend; the
#                                                       provider itself is whatever
#                                                       the ModelConfig points at
#   kagent-rustfs-credentials  ate-system/AWS_ACCESS_KEY_ID   snapshot store
#                              ate-system/AWS_SECRET_ACCESS_KEY
#
# The model key is read from $MODEL_API_KEY, or from
# ~/.kube/kagent/model-api-key (must be mode 600). The Secret is deliberately
# provider-neutral: today it holds an OpenCode Go key, tomorrow it could hold
# an OpenRouter one, and nothing renames. The Secret is deliberately
# provider-neutral: today it holds an OpenCode Go key, tomorrow it could hold
# an OpenRouter one, and nothing renames. The RustFS keys are
# generated locally: nothing outside the cluster ever needs to know them, and
# the chart would otherwise force them into plaintext Helm values. Both RustFS
# and its clients read this one Secret, so they cannot drift apart.
#
# Outputs (safe to commit, and meant to be):
#   cluster/secrets/sealed/kagent-model.yaml
#   cluster/secrets/sealed/kagent-rustfs-credentials.yaml
set -euo pipefail
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out_dir="$root/cluster/secrets/sealed"
key_file=${MODEL_KEY_FILE:-"$HOME/.kube/kagent/model-api-key"}

# --model-only: re-seal just kagent-model, for a provider switch. The RustFS
# keys are NOT regenerated: a naive re-run would seal fresh keys and break
# snapshot auth until rustfs, atelet and the Substrate API server are all
# restarted, so switching the model backend must never touch them.
model_only=false
case "${1:-}" in
  --model-only) model_only=true ;;
  "")           ;;
  *)            echo "usage: $0 [--model-only]" >&2; exit 2 ;;
esac

for cmd in kubeseal openssl python3 kubectl; do
  command -v "$cmd" >/dev/null || { echo "missing command: $cmd" >&2; exit 1; }
done
: "${KUBECONFIG:?set KUBECONFIG to the cluster kubeconfig (kubeseal reads the controller cert through it)}"

if [[ -z "${MODEL_API_KEY:-}" ]]; then
  [[ -f "$key_file" ]] || {
    echo "set MODEL_API_KEY, or write the key to $key_file (mode 600)" >&2
    exit 1
  }
  mode=$(stat -c '%a' "$key_file")
  [[ "$mode" == "600" ]] || { echo "refusing to read $key_file: mode is $mode, expected 600" >&2; exit 1; }
  MODEL_API_KEY=$(<"$key_file")
fi
[[ -n "$MODEL_API_KEY" ]] || { echo "Model key is empty" >&2; exit 1; }

if [ "$model_only" = false ]; then
  RUSTFS_ACCESS_KEY=${RUSTFS_ACCESS_KEY:-$(openssl rand -hex 10 | tr 'a-f' 'A-F')}
  RUSTFS_SECRET_KEY=${RUSTFS_SECRET_KEY:-$(openssl rand -base64 40 | tr -d '\n')}
fi

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

export MODEL_API_KEY
[ "$model_only" = false ] && export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY

python3 - "$tmpdir" <<'PY'
import json, os, sys
out = sys.argv[1]
secrets = {
    "model": {
        "metadata": {"name": "kagent-model", "namespace": "kagent"},
        "stringData": {"MODEL_API_KEY": os.environ["MODEL_API_KEY"]},
    },
}
if "RUSTFS_ACCESS_KEY" in os.environ:
    secrets["rustfs"] = {
        "metadata": {"name": "kagent-rustfs-credentials", "namespace": "ate-system"},
        "stringData": {
            "AWS_ACCESS_KEY_ID": os.environ["RUSTFS_ACCESS_KEY"],
            "AWS_SECRET_ACCESS_KEY": os.environ["RUSTFS_SECRET_KEY"],
        },
    }
for name, body in secrets.items():
    body.update({"apiVersion": "v1", "kind": "Secret", "type": "Opaque"})
    with open(os.path.join(out, f"{name}.json"), "w", encoding="utf-8") as handle:
        json.dump(body, handle)
PY

pairs="model:kagent-model"
[ "$model_only" = false ] && pairs="$pairs rustfs:kagent-rustfs-credentials"
for pair in $pairs; do
  src=${pair%%:*}
  name=${pair##*:}
  # strict scope: the sealed value is bound to this namespace AND this name, so
  # it cannot be replayed into another namespace to read it back.
  kubeseal --format yaml --scope strict < "$tmpdir/$src.json" > "$out_dir/$name.yaml"
  chmod 0644 "$out_dir/$name.yaml"
  echo "wrote $out_dir/$name.yaml"
done

if [ "$model_only" = true ]; then
  cat <<'EOF'

Commit the re-sealed kagent-model.yaml, then apply it by hand:

  kubectl apply -f cluster/secrets/sealed/kagent-model.yaml

No Argo Application manages cluster/secrets/sealed/ - the payloads are
applied manually (the bootstrap script does the same on rebuild), and the
controller unseals any SealedSecret regardless of who applied it. RustFS is
untouched. If this was a provider switch, the ModelConfig edit is the other
half - see docs/kagent.md, "Switching the model backend".
EOF
  exit 0
fi

cat <<'EOF'

Commit those two files, then apply them by hand - no Argo Application manages
cluster/secrets/sealed/ (the bootstrap script applies the payloads the same way
on rebuild; the sealed-secrets Application only syncs the controller itself).
The controller unseals any SealedSecret regardless of who applied it:

  kubectl apply -f cluster/secrets/sealed/kagent-model.yaml
  kubectl apply -f cluster/secrets/sealed/kagent-rustfs-credentials.yaml

Verify before syncing kagent:

  kubectl -n kagent get secret kagent-model
  kubectl -n ate-system get secret kagent-rustfs-credentials

Keep the RustFS keys somewhere restorable if you regenerate them: changing them
means updating the SealedSecret AND restarting rustfs, atelet and the Substrate
API server, or snapshot reads and writes fail authentication.
EOF
