#!/usr/bin/env bash
# setup.sh <z|a|b|c> : namespace + StorageClasses, app secret (random, never printed), client code ConfigMap,
# the CNPG cluster lab-<setup>, the ledger client pod, and the ledger table. Idempotent.
source "$(dirname "$0")/lib.sh"; S=$1; C=lab-$S; guard
$K apply -f $LAB/k8s/00-base.yaml
if ! $KN get secret lab-app-creds >/dev/null 2>&1; then
  $KN create secret generic lab-app-creds --type=kubernetes.io/basic-auth \
     --from-literal=username=lab --from-literal=password="$(openssl rand -hex 24)" >/dev/null
  log "secret lab-app-creds created (value not printed)"
fi
$KN create configmap lab-client-code --from-file=$LAB/client/ledger.py --from-file=$LAB/client/reconcile.py \
   --dry-run=client -o yaml | $K apply -f - >/dev/null
python3 $LAB/k8s/gen-cluster.py $S | $K apply -f -
$K apply -f $LAB/k8s/client.yaml
$KN wait pod/ledger --for=condition=Ready --timeout=300s
deadline=$(( $(date +%s) + 900 ))
until [ "$($KN get cluster $C -o jsonpath='{.status.phase}' 2>/dev/null)" = "Cluster in healthy state" ]; do
  [ $(date +%s) -lt $deadline ] || die "$C not healthy in 15 min"; sleep 10; done
$KN exec ledger -- psql -h $C-rw -v ON_ERROR_STOP=1 -qc "CREATE TABLE IF NOT EXISTS ledger(
  id uuid PRIMARY KEY, writer int NOT NULL, seq bigint NOT NULL, server_ts timestamptz NOT NULL DEFAULT clock_timestamp())"
log "setup $S done: $C healthy, ledger table present"
