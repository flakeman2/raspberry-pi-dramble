#!/usr/bin/env bash
# Upload the homepage's binary assets from git to the mysite-content PVC.
#
# Git owns the assets (cluster/workloads/mysite/assets/) so a rebuilt cluster
# reproduces the whole homepage: Argo applies the manifests, this script
# pushes the assets, and the pod's index-copy initContainer writes the page
# itself (configmap-index.yaml). The PVC is runtime storage only — binary
# does not belong in ConfigMaps — and stays covered by the daily Longhorn
# backup in the meantime.
#
# Run from the workstation after the mysite-nginx Application has synced:
#
#   export KUBECONFIG=~/.kube/config-dramble-k3s
#   ./scripts/setup-mysite-content.sh
#
# Idempotent: every run overwrites the PVC copies with the git versions, so
# it doubles as the "git is authoritative" reset after any manual docroot
# edit. Each file is verified by size against the live URL after upload.
set -euo pipefail

ASSETS_DIR="$(cd "$(dirname "$0")/../cluster/workloads/mysite/assets" && pwd)"
NS="mysite-nginx"
DEPLOY="mysite-nginx"
DOCROOT="/usr/share/nginx/html"
BASE_URL="https://devinflake.com"

shopt -s nullglob
files=("$ASSETS_DIR"/*)
shopt -u nullglob
[ "${#files[@]}" -gt 0 ] || { echo "no assets in $ASSETS_DIR" >&2; exit 1; }

for f in "${files[@]}"; do
  name="$(basename "$f")"
  # The name lands in an sh -c string inside the pod: refuse anything
  # outside [A-Za-z0-9._-] rather than quote our way around path tricks.
  [ "$name" = "${name//[^A-Za-z0-9._-]/}" ] || { echo "refusing unsafe name: $name" >&2; exit 1; }
  size=$(wc -c < "$f")
  cat "$f" | kubectl -n "$NS" exec -i "deploy/$DEPLOY" -- sh -c "cat > $DOCROOT/$name"
  served=$(curl -fsSI --max-time 15 "$BASE_URL/$name" | tr -d '\r' \
           | awk 'tolower($1) == "content-length:" {print $2}')
  if [ "$served" != "$size" ]; then
    echo "verify failed: $name served ${served:-nothing}, expected $size" >&2
    exit 1
  fi
  echo "ok  $name ($size bytes)"
done

echo "homepage assets in sync with git (${#files[@]} files)"
