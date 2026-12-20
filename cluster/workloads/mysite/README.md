# mysite-nginx: the Dramble homepage

`devinflake.com` / `flakeman2.com` — one `nginx:1.31.8` pod behind Traefik.

## Where the content lives

| What | Where | Why |
|---|---|---|
| `index.html` | **git** — ConfigMap `mysite-index`, copied onto the volume by the `index-copy` initContainer | the page is text: it belongs in reviewable PRs |
| photos, icons, `site.webmanifest`, `white-background.png` | **PVC** `mysite-content` (Longhorn, 1Gi) | binary assets do not diff |

Until 2026-12-20 the page itself also lived only on the PVC, and homepage
edits were invisible to git. The ConfigMap changed that: every homepage edit
is now a PR to this directory.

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

## Adding a binary asset (photo, screenshot)

Assets stay out of git. Copy them onto the PVC and reference them from the
page in the same PR:

```bash
cat <file> | kubectl -n mysite-nginx exec -i deploy/mysite-nginx -- \
  sh -c 'cat > /usr/share/nginx/html/<file>'
```

Downscale first if it came off a phone or a screenshot tool — the homepage is
served from a residential uplink (`magick <file> -resize x640 -strip out.png`
took `white-background.png` from 1.7 MB to 339 KB at display resolution).

The tool links on the page point at the dashboards (`cluster/dashboards/`);
`Kagent UI` is `kagent.devinflake.com`, behind the shared `authsecret`
basic-auth credential. The repo links include the coach's app repo,
[kagent-coach](https://github.com/flakeman2/kagent-coach) — the source side
of the seam described in `docs/kagent.md`.
