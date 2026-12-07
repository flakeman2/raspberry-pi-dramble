#!/usr/bin/env bash
# Render the kagent / Agent Substrate Helm charts exactly as the Argo CD
# Applications in gitops/addons/kagent/ declare them — same repo, chart,
# version, release name, namespace and values file. CI runs this so the staged
# kagent install cannot silently stop rendering while it waits for the
# Kubernetes 1.37 hop; run it locally after editing any values file:
#
#   ./scripts/render-kagent-charts.sh            # writes rendered/kagent-*.yaml
#
# Nothing is applied. Release names come from the Applications because upstream
# requires `substrate` and `substrate-atelet` exactly, and a hand-copied `helm
# template` command is precisely where that would drift.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=${1:-"$root/rendered"}
app_dir="$root/gitops/addons/kagent"

command -v helm >/dev/null || { echo "missing command: helm" >&2; exit 1; }
python3 -c 'import yaml' >/dev/null 2>&1 || {
  echo "missing python module: yaml (pip install pyyaml)" >&2
  exit 1
}

mkdir -p "$out"
plan=$(mktemp)
trap 'rm -f "$plan"' EXIT

python3 - "$app_dir" > "$plan" <<'PY'
import glob, sys, yaml

for path in sorted(glob.glob(f"{sys.argv[1]}/*.yaml")):
    for doc in yaml.safe_load_all(open(path, encoding="utf-8")):
        if not doc or doc.get("kind") != "Application":
            continue
        spec = doc["spec"]
        sources = spec.get("sources") or ([spec["source"]] if spec.get("source") else [])
        for source in sources:
            if "chart" not in source:
                continue
            helm = source.get("helm", {})
            values = ""
            for entry in helm.get("valueFiles", []):
                # `$values/` is Argo CD's ref to this repository; locally the
                # file is simply at that path in the checkout.
                values = entry.replace("$values/", "", 1)
            print("\t".join([
                doc["metadata"]["name"],
                helm.get("releaseName", doc["metadata"]["name"]),
                source["repoURL"],
                source["chart"],
                str(source["targetRevision"]),
                spec["destination"]["namespace"],
                values,
            ]))
PY

count=0
while IFS=$'\t' read -r name release repo chart version ns values; do
  args=(template "$release" "oci://$repo/$chart" --version "$version" --namespace "$ns")
  if [ -n "$values" ]; then
    args+=(-f "$root/$values")
  fi
  helm "${args[@]}" > "$out/kagent-$name.yaml"
  printf '  %-24s %s resources\n' "kagent-$name" "$(grep -c '^kind:' "$out/kagent-$name.yaml")"
  count=$((count + 1))
done < "$plan"

echo "  kagent chart renders: ${count}"
