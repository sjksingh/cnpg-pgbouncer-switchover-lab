#!/usr/bin/env bash
# Workaround from cloudnative-pg#11676: apps log in as a separate MANAGED role that is a member of the owner.
set -euo pipefail; K="kubectl --context ${LAB_CTX:?set LAB_CTX} -n ${LAB_NS:-pg-maz-lab}"
# idempotent: the secret is created once (random, never printed); re-runs keep the password
$K get secret lab-app-user >/dev/null 2>&1 || $K create secret generic lab-app-user --type=kubernetes.io/basic-auth \
  --from-literal=username=lab_app --from-literal=password="$(openssl rand -hex 24)"
$K label secret lab-app-user cnpg.io/reload=true --overwrite
$K patch cluster lab-b --type=merge -p '{"spec":{"managed":{"roles":[{"name":"lab_app","ensure":"present","login":true,"inRoles":["lab"],"passwordSecret":{"name":"lab-app-user"}}]}}}'
for i in $(seq 1 30); do s=$($K get cluster lab-b -o jsonpath='{.status.managedRolesStatus.byStatus.reconciled}'); echo "$s" | grep -q lab_app && break; sleep 2; done; echo "managed roles reconciled: $s"
P=$($K get cluster lab-b -o jsonpath='{.status.currentPrimary}')
$K exec $P -c postgres -- psql -XAt -d lab -c "ALTER ROLE lab_app SET statement_timeout = 5000" -c "select rolname, rolconfig, pg_has_role('lab_app','lab','USAGE') from pg_roles where rolname='lab_app'"
