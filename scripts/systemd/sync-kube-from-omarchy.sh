#!/bin/bash
set -euo pipefail
echo "=== Sync started: $(date '+%Y-%m-%d %H:%M:%S') ==="
/usr/bin/rsync -avzu --delete -e "ssh -o BatchMode=yes -o ConnectTimeout=10" dflake@omarchy:~/.kube/ /home/dflake/.kube/
