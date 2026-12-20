#!/usr/bin/env bash
# Create the roles, logins and schemas that kagent 1.0, Agent Substrate and the
# coach expect in the bundled PostgreSQL, then verify them.
#
# Run from the workstation, after the `kagent-prereqs` Application has synced
# and the substrate-podcert release is installed (the database pod needs the
# podcert controller to issue its server certificate):
#
#   export KUBECONFIG=~/.kube/config-dramble-k3s
#   ./scripts/setup-kagent-database.sh
#
# This replaces the two `psql "$ADMIN_CONNECTION_STRING" ...` steps in the
# upstream Helm install guide. There is no admin connection string here: the
# database accepts certificate logins only over the network, so the script uses
# the superuser over the pod's local socket via `kubectl exec`, exactly as
# `kagent install` does. Nothing is printed but role/schema names.
#
# Idempotent. Passwords are passed as EMPTY on purpose — that is what makes the
# logins certificate-only.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
sql_dir="$root/cluster/kagent/sql"

: "${KUBECONFIG:?set KUBECONFIG to the cluster kubeconfig}"
command -v kubectl >/dev/null || { echo "missing command: kubectl" >&2; exit 1; }

for f in 00-kagent-setup.sql 01-substrate-setup.sql 02-coach-setup.sql; do
  [ -f "$sql_dir/$f" ] || { echo "missing $sql_dir/$f" >&2; exit 1; }
done

echo "waiting for the database pod..."
kubectl -n kagent rollout status deployment/kagent-postgresql --timeout=10m

# -d kagent for every script: the kagent and substrate schemas live in that
# database, and the coach's read grants target it too.
psql_exec() {
  kubectl -n kagent exec -i deployment/kagent-postgresql -c postgresql -- \
    psql -U postgres -d kagent --no-psqlrc --set=ON_ERROR_STOP=1 "$@"
}

echo "== kagent database (the entrypoint that used to create it is gone) =="
# Same idiom as 02-coach-setup.sql: \gexec runs the generated statement.
kubectl -n kagent exec -i deployment/kagent-postgresql -c postgresql -- \
  psql -U postgres -d postgres --no-psqlrc --set=ON_ERROR_STOP=1 --file=- <<'SQL'
SELECT 'CREATE DATABASE kagent' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'kagent')
\gexec
SQL

echo "== kagent roles and schema =="
psql_exec --single-transaction \
  --set=kagent_schema=kagent \
  --set=kagent_owner_role=kagent_owner \
  --set=kagent_owner_user=kagent_owner_user \
  --set=kagent_owner_password= \
  --set=kagent_readwrite_role=kagent_readwrite \
  --set=kagent_readwrite_user=kagent_readwrite_user \
  --set=kagent_readwrite_password= \
  --file=- < "$sql_dir/00-kagent-setup.sql"

echo "== substrate roles and schema =="
psql_exec --single-transaction \
  --set=substrate_schema=substrate \
  --set=substrate_owner_role=substrate_owner \
  --set=substrate_owner_user=substrate_owner_user \
  --set=substrate_owner_password= \
  --set=substrate_readwrite_role=substrate_readwrite \
  --set=substrate_readwrite_user=substrate_readwrite_user \
  --set=substrate_readwrite_password= \
  --file=- < "$sql_dir/01-substrate-setup.sql"

echo "== coach login and database (no transaction: CREATE DATABASE) =="
psql_exec --set=kagent_owner_role=kagent_owner \
  --file=- < "$sql_dir/02-coach-setup.sql"

echo "== verify =="
psql_exec --command="SELECT rolname, rolcanlogin, rolpassword IS NULL AS passwordless FROM pg_authid WHERE rolname IN ('kagent_owner_user','kagent_readwrite_user','substrate_owner_user','substrate_readwrite_user','coach_user') ORDER BY 1;"
psql_exec --command="SELECT nspname AS schema, pg_get_userbyid(nspowner) AS owner FROM pg_namespace WHERE nspname IN ('kagent','substrate') ORDER BY 1;"
psql_exec --command="SELECT datname, pg_get_userbyid(datdba) AS owner FROM pg_database WHERE datname IN ('kagent','coach') ORDER BY 1;"

echo "done. Every login above must report passwordless = t."
