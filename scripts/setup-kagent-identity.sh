#!/usr/bin/env bash
# One-time identity bootstrap for Agent Substrate (kagent 1.0).
#
# No Helm chart creates the CA/JWT pools, the actor-id-ca-certs Secret or the
# ate-api-authentication ConfigMap; `kagent install` does it imperatively. This
# script is that step for the GitOps install, and it must run BEFORE the
# substrate-podcert / substrate-atelet / substrate releases are synced, because
# their pods mount these Secrets and otherwise sit in ContainerCreating.
#
#   export KUBECONFIG=~/.kube/config-dramble-k3s
#   ./scripts/setup-kagent-identity.sh
#
# Prerequisites: kubectl, jq, openssl, and the kubectl-ate plugin from the
# Substrate v1.0.0 release:
#   curl -fsSL -o kubectl-ate \
#     "https://github.com/kagent-dev/substrate/releases/download/v1.0.0/kubectl-ate-$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
#   chmod +x kubectl-ate && sudo mv kubectl-ate /usr/local/bin/
#
# Re-running is safe: existing pools are left alone, because deleting a pool
# invalidates every certificate it signed. To rotate, delete that pool's Secret
# yourself and re-run — and know that you are re-issuing identities.
set -euo pipefail

: "${KUBECONFIG:?set KUBECONFIG to the cluster kubeconfig}"
for cmd in kubectl jq openssl; do
  command -v "$cmd" >/dev/null || { echo "missing command: $cmd" >&2; exit 1; }
done
kubectl ate version >/dev/null 2>&1 || kubectl ate --help >/dev/null 2>&1 || {
  echo "missing kubectl-ate plugin (see the header of this script)" >&2
  exit 1
}

SIGNER_NS=podcertificate-controller-system
ATE_NS=ate-system

for ns in "$SIGNER_NS" "$ATE_NS" kagent coach; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done
# Required by Substrate's own NetworkPolicies; the kagent controller is an API
# client and is dropped without it.
kubectl label namespace kagent ate.dev/api-access=true --overwrite >/dev/null

make_pool() { # $1 kind (ca|jwt), $2 name, $3 namespace, $4 key type (ca only)
  local kind=$1 name=$2 ns=$3 key_type=${4:-}
  if kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
    echo "  keep    $ns/$name (already exists)"
    return
  fi
  if [ "$kind" = ca ]; then
    kubectl ate admin make-ca-pool --ca-id=1 --key-type="$key_type" \
      --name="$name" --secret-namespace="$ns" >/dev/null
  else
    kubectl ate admin make-jwt-pool --key-id=1 \
      --name="$name" --secret-namespace="$ns" >/dev/null
  fi
  echo "  created $ns/$name"
}

echo "== signer pools (service DNS, PostgreSQL logins, pod identity) =="
for pool in service-dns-ca-pool postgres-ca-pool pod-identity-ca-pool; do
  make_pool ca "$pool" "$SIGNER_NS" ED25519
done

echo "== actor identity pools =="
make_pool jwt actor-id-jwt-pool "$ATE_NS"
make_pool ca actor-id-ca-pool "$ATE_NS" ED25519

echo "== egress CA pool (terminates agent TLS to inject provider credentials) =="
make_pool ca egress-mitm-ca-pool "$ATE_NS" ECDSAP256

echo "== actor-id-ca-certs =="
# A CA certificate, not key material: this is the public root the API server
# verifies actor credentials against.
actor_id_ca_root="$(kubectl get secret actor-id-ca-pool -n "$ATE_NS" \
  -o jsonpath='{.data.pool}' | base64 --decode \
  | jq -r '.CAs[0].RootCertificateDER' | base64 --decode \
  | openssl x509 -inform der -outform pem)"
kubectl create secret generic actor-id-ca-certs -n "$ATE_NS" \
  --from-literal=ca.crt="$actor_id_ca_root" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "  applied $ATE_NS/actor-id-ca-certs"

echo "== ate-api-authentication =="
k8s_issuer="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
echo "  cluster issuer: $k8s_issuer"

# The ConfigMap's shape depends on whether other clients can reach the issuer's
# discovery document. k3s advertises https://kubernetes.default.svc.cluster.local,
# which is only resolvable in-cluster, so it takes the in-cluster form: the API
# server uses its own projected ServiceAccount CA and token. Setting
# certificateAuthorityFile for a *public* issuer would break its TLS handshake,
# which is why this is probed rather than assumed.
if curl --max-time 5 -fsS "$k8s_issuer/.well-known/openid-configuration" >/dev/null 2>&1; then
  echo "  issuer is publicly reachable -> external form"
  kubectl create configmap ate-api-authentication -n "$ATE_NS" \
    --from-literal=authentication.yaml="jwtProviders:
- name: kubernetes
  issuer: ${k8s_issuer}
  audiences: [api.ate-system.svc]
" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
else
  echo "  issuer is not publicly reachable -> in-cluster form"
  kubectl create configmap ate-api-authentication -n "$ATE_NS" \
    --from-literal=authentication.yaml="jwtProviders:
- name: kubernetes
  issuer: ${k8s_issuer}
  audiences: [api.ate-system.svc]
  certificateAuthorityFile: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  discoveryTokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

cat <<'EOF'

Identity is ready. Next, in this order:
  1. sync kagent-crds and substrate-crds
  2. sync kagent-prereqs (namespaces, PostgreSQL, RustFS)
  3. sync substrate-podcert
  4. ./scripts/setup-kagent-database.sh
  5. sync substrate-atelet, wait for the atelet DaemonSet, then substrate
  6. sync kagent, then the coach
EOF
