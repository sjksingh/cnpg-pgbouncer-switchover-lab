#!/usr/bin/env bash
# prun.sh <path: direct|tx|txt> <event: sw|swp|kill> <n> [pre_s=60] [min_post_s=150]
#  direct = clients -> lab-b-rw ; tx = clients -> Pooler pool-tx ; txt = clients -> Pooler pool-txt (tuned)
#  txm = clients -> Pooler pool-tx, logging in as the managed role lab_app (inRoles: [lab]); workaround from cnpg#11676
#  sw   = planned switchover, the way `kubectl cnpg promote` does it (status patch), no pooler pause
#  swp  = the CNPG-documented procedure: pooler paused=true -> switchover -> paused=false once -rw accepts a write
#  swpn = same, but resume as soon as status.currentPrimary flips (the naive trigger; run tx-swp-1 used it)
#  kill = primary pod force-deleted (grace 0): an unplanned loss of the primary
# One run: reset -> ledger load -> pre_s steady -> event -> >= min_post_s and until healthy, +30 s -> reconcile -> results.tsv
source "$(dirname "$0")/lib.sh"
PATH_=$1; EV=$2; RN=$3; PRE=${4:-60}; POST=${5:-150}; C=lab-b; export C; guard
LENV=""
case $PATH_ in direct) H=lab-b-rw; PL=;; txm) H=pool-tx; PL=pool-tx; LENV="PGUSER=lab_app PGPASSWORD=$($KN get secret lab-app-user -o jsonpath='{.data.password}' | base64 -d)";; tx) H=pool-tx; PL=pool-tx;; txt) H=pool-txt; PL=pool-txt;; *) die "path";; esac
case $EV in swp|swpn) [ -z "$PL" ] && die "pause needs a pooler path";; esac; [ "$EV" = x ] && die "swp needs a pooler path"
RD=$LAB/runs/$PATH_-$EV-$RN-$(date -u +%Y%m%dT%H%M%SZ); mkdir -p $RD; exec > >(tee -a $RD/run.log) 2>&1
mark(){ echo "$(epoch) $*" >> $RD/marks.txt; log "$*"; }
log "run $RD"; "$LAB/bin/reset.sh" $C
[ -z "$PL" ] || { $KN patch pooler $PL --type=merge -p '{"spec":{"pgbouncer":{"paused":false}}}' >/dev/null
  $KN rollout status deploy/$PL --timeout=120s >/dev/null; }
pp=$(primary_pod); TGT=$($KN get pods -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | sort | head -1)
{ echo "path=$PATH_ host=$H event=$EV run=$RN pre=$PRE post=$POST primary=$pp target=$TGT"
  $K -n cnpg-system get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}'
  $KN get cluster $C -o yaml; [ -z "$PL" ] || { $KN get pooler $PL -o yaml; $KN get deploy $PL -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'; }
} > $RD/context.txt
"$LAB/bin/observe.sh" $RD & OBS=$!
[ -z "$PL" ] || for p in $($KN get pods -l cnpg.io/poolerName=$PL -o name); do $KN logs -f --tail=0 $p > $RD/$(basename $p).log 2>&1 & done
$KN exec ledger -- sh -c "rm -f /out/ledger.jsonl /out/done /out/stop; nohup sh -c '$LENV python3 /lab/ledger.py --host $H --seconds 3600 --out /out/ledger.jsonl > /out/ledger.stdout 2>&1; touch /out/done' >/dev/null 2>&1 &"
pwfp(){ $KN exec $(primary_pod) -c postgres -- psql -XAtc "select md5(rolpassword) from pg_authid where rolname='lab'" 2>&1 || true; }
echo "pw_fingerprint_before $(pwfp)" >> $RD/context.txt
log "load on $H, steady ${PRE}s"; sleep $PRE
promote(){ $KN patch cluster $C --subresource=status --type=merge -p "{\"status\":{\"targetPrimary\":\"$TGT\",\"phase\":\"Switchover in progress\",\"phaseReason\":\"Switching over to $TGT\"}}" >/dev/null; }
case $EV in
  sw)   FT=$(epoch); promote; mark "EVENT switchover $pp -> $TGT";;
  swp|swpn) FT=$(epoch); $KN patch pooler $PL --type=merge -p '{"spec":{"pgbouncer":{"paused":true}}}' >/dev/null; mark "EVENT pooler paused"
        promote; mark "switchover $pp -> $TGT issued"
        until [ "$($KN get cluster $C -o jsonpath='{.status.currentPrimary}')" = "$TGT" ]; do sleep 0.5; done; mark "currentPrimary=$TGT"
        if [ "$EV" = swp ]; then  # the new primary must actually take a write through -rw before the pooler resumes
          until $KN exec ledger -- psql -h $C-rw -XAtc "select pg_is_in_recovery()" 2>/dev/null | grep -qx f; do sleep 0.5; done; mark "-rw writable"; fi
        $KN patch pooler $PL --type=merge -p '{"spec":{"pgbouncer":{"paused":false}}}' >/dev/null; mark "pooler resumed";;
  kill) FT=$(epoch); $KN delete pod $pp --grace-period=0 --force >/dev/null 2>&1; mark "EVENT force-delete $pp";;
  *) die "event";;
esac
echo $FT > $RD/fault_ts
( until [ "$($KN get cluster $C -o jsonpath='{.status.currentPrimary}')" != "$pp" ]; do sleep 0.5; done; mark "currentPrimary changed to $($KN get cluster $C -o jsonpath='{.status.currentPrimary}')" ) &
while [ $(date +%s) -lt $(( ${FT%.*} + POST )) ]; do sleep 5; done
dl=$(( $(date +%s) + 1200 ))
until [ "$($KN get cluster $C -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ]; do [ $(date +%s) -lt $dl ] || { log "NOT healthy in 20 min"; break; }; sleep 5; done
mark "cluster healthy"; echo "pw_fingerprint_after $(pwfp)" >> $RD/context.txt
NP=$($KN get cluster $C -o jsonpath='{.status.currentPrimary}'); $KN logs $NP -c postgres --since=10m 2>/dev/null | grep -iE '"msg":"[^"]*(role|password|secret)' > $RD/newprimary-roles.log || true
sleep 30
$KN exec ledger -- touch /out/stop; until $KN exec ledger -- test -e /out/done 2>/dev/null; do sleep 2; done; log "load stopped"
$KN exec ledger -- python3 /lab/reconcile.py --host $C-rw --log /out/ledger.jsonl --fault-ts $FT > $RD/reconcile.json || { log "RECONCILE FAILED"; touch $RD/STOP; exit 3; }
$KN exec ledger -- gzip -1c /out/ledger.jsonl > $RD/ledger.jsonl.gz; $KN exec ledger -- cat /out/ledger.stdout > $RD/ledger.stdout || true
touch $RD/STOP; wait $OBS || true; kill $(jobs -p) 2>/dev/null || true
$KN get events --sort-by=.lastTimestamp > $RD/events.txt
python3 - "$RD" "$PATH_" "$EV" "$RN" >> $LAB/results.tsv <<'PY'
import json,sys,os; d,p,e,n=sys.argv[1:]; r=json.load(open(os.path.join(d,"reconcile.json")))
print("\t".join(map(str,[os.path.basename(d),p,e,n,r.get("rto_s"),r.get("gap_start_rel_s"),r.get("gap_end_rel_s"),r.get("err_first_s"),r.get("data_loss"),r.get("in_doubt_committed"),r.get("in_doubt_lost"),r.get("acked"),r.get("in_doubt"),r.get("failed"),r.get("connect_fail")])))
PY
log "run done: $(tail -1 $LAB/results.tsv)"
