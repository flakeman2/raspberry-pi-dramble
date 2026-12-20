#!/usr/bin/env bash
# Install the k3s control-plane node (dflake-nettop).
#
# Run on the x86_64 server as a user with sudo:
#   sudo ./scripts/install-server.sh
#
# The node is tainted so workloads never compete with the kine datastore for
# its disk. NETTOP_IP overrides the TLS SAN if the server is re-addressed.
#
# Pin K3S_VERSION to reproduce the live cluster. The target stack is
# v1.37.4+k3s1 — inside the tested range of both Longhorn 1.13.1 (1.34-1.37)
# and Argo CD 3.6 (1.34-1.37). The patch hop from v1.37.3 exists solely for
# the containerd AppArmor fix (upstream k3s#15079): without it, no signal
# between processes inside any container works on Ubuntu 26.04.
# and Argo CD 3.6 (1.34-1.37). See docs/upgrade.md for the full
# component matrix; bump this only alongside the add-on pins in
# scripts/install-addons.sh.
set -euo pipefail

K3S_VERSION="${K3S_VERSION:-v1.37.4+k3s1}"
NETTOP_IP="${NETTOP_IP:-192.168.0.44}"

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root (sudo $0)" >&2
  exit 1
fi

curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION="${K3S_VERSION}" \
  INSTALL_K3S_EXEC="server --disable servicelb --disable local-storage --disable traefik --tls-san ${NETTOP_IP} --tls-san dflake-nettop --node-taint node-role.kubernetes.io/control-plane=true:NoSchedule" \
  sh -

# Load the corrected container AppArmor profile before k3s starts.
# See cluster/apparmor/README.md: without this, on Ubuntu 26.04 hosts no
# signal between processes inside any container succeeds (k3s#15079), which
# breaks gosu, postgres recovery and every multi-process server.
PROFILE="$(dirname "$0")/../cluster/apparmor/cri-containerd.apparmor.d"
if [ -x /usr/sbin/apparmor_parser ]; then
  install -D -m 0644 "$PROFILE" /etc/apparmor.d/cri-containerd.apparmor.d
  apparmor_parser -r /etc/apparmor.d/cri-containerd.apparmor.d \
    || echo "WARNING: apparmor_parser failed; intra-container signals will be broken (k3s#15079)" >&2
else
  echo "NOTE: apparmor_parser not found; skipping profile load" >&2
fi

echo "waiting for the node to register..."
for _ in $(seq 1 60); do
  if k3s kubectl get node "$(hostname)" >/dev/null 2>&1; then
    break
  fi
  sleep 5
done

echo
echo "k3s server installed: $(k3s --version | head -1)"
echo "join token: $(cat /var/lib/rancher/k3s/server/node-token)"
echo "kubeconfig: /etc/rancher/k3s/k3s.yaml"
