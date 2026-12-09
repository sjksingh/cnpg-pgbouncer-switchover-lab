#!/usr/bin/env bash
# pooling-setup.sh : after `setup.sh b`. The two Poolers + statement_timeout on the app role (the CNPG Pooler ignores
# the `options` startup parameter, so a per-connection timeout would silently not apply through it). Idempotent.
source "$(dirname "$0")/lib.sh"; C=lab-b; guard
$K apply -f $LAB/k8s/pool-tx.yaml -f $LAB/k8s/pool-txt.yaml
for p in pool-tx pool-txt; do until $KN get deploy $p >/dev/null 2>&1; do sleep 2; done; $KN rollout status deploy/$p --timeout=180s; done
$KN exec $(primary_pod) -c postgres -- psql -XAt -d lab -c "ALTER ROLE lab SET statement_timeout = 5000"
for h in pool-tx pool-txt; do log "$h: $($KN exec ledger -- psql -h $h -XAtc "select current_setting('statement_timeout')")"; done
