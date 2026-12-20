# mysite-nginx: the Dramble homepage

`devinflake.com` / `flakeman2.com` — one `nginx:1.31.8` pod behind Traefik.

## Where the content lives

| What | Where | Why |
|---|---|---|
| `index.html` | **git** — ConfigMap `mysite-index`, copied onto the volume by the `index-copy` initContainer | the page is text: it belongs in reviewable PRs |
| photos, icons, `site.webmanifest`, `white-background.png` | **git** — `assets/` in this directory, pushed to the PVC by `scripts/setup-mysite-content.sh` | binary does not belong in ConfigMaps, but it must still be reproducible |
| runtime copies of both | **PVC** `mysite-content` (Longhorn, 1Gi, covered by the daily Longhorn backup) | nginx serves from a volume; the PVC is storage, not source of truth |

Until 2026-12-20 nothing about the page was in git, and homepage edits were
invisible to review. Now everything is: the page as a ConfigMap, the assets as
plain files, and one script that makes the PVC match git. A rebuilt cluster
reproduces the whole homepage from Argo sync plus that one script.

## Editing the homepage

1. Edit `index.html` inside `configmap-index.yaml`.
2. Regenerate the pod-roll checksum and update the `checksum/mysite-index`
   annotation in `deployment.yaml`:

   ```bash
   # take the first 16 hex chars of:
   sha256sum <(sed -n '/^data:/,$p' cluster/workloads/mysite/configmap-index.yaml | tail -n +3 | sed 's/^    //')
   ```

   Without the annotation change the pod keeps serving the old page: subPath
   and init-copied files are only refreshed on a pod start.
3. PR to `dev`. After merge, Argo syncs, the changed annotation rolls the
   pod, and the initContainer copies the new page over the PVC copy.

## Adding or changing a binary asset (photo, screenshot, icon)

1. Downscale if it came off a phone or a screenshot tool — the homepage is
   served from a residential uplink. (`magick <file> -resize x640 -strip out.png`
   took `white-background.png` from 1.7 MB to 339 KB at display resolution.)
2. Drop the file into `assets/` and reference it from the page, both in the
   same PR.
3. After merge (or from the PR branch, to verify), push and verify it:

   ```bash
   export KUBECONFIG=~/.kube/config-dramble-k3s
   ./scripts/setup-mysite-content.sh
   ```

   The script is idempotent and verifies every file by size against the live
   URL, so it is also the "git is authoritative" reset after any manual
   docroot edit.

The tool links on the page point at the dashboards (`cluster/dashboards/`);
`Kagent UI` is `kagent.devinflake.com`, behind the shared `authsecret`
basic-auth credential. The repo links include the coach's app repo,
[kagent-coach](https://github.com/flakeman2/kagent-coach) — the source side
of the seam described in `docs/kagent.md`.
