#!/usr/bin/env bash
# reset.sh <cluster> : back to a known state: lab nodes Ready/schedulable/untainted, stopped lab instances started,
# cluster healthy, multi-AZ volumes in-sync, ledger table empty.
source "$(dirname "$0")/lib.sh"; C=$1; guard
for n in $($K get nodes -l lab=pg-maz -o name | cut -d/ -f2); do
  $K taint node "$n" node.kubernetes.io/out-of-service- >/dev/null 2>&1 || true; $K uncordon "$n" >/dev/null
done
for i in $($A ec2 describe-instances $P --filters Name=tag:purpose,Values=multiaz-ebs-lab Name=instance-state-name,Values=stopped,stopping --query 'Reservations[].Instances[].InstanceId' --output text); do
  log "starting stopped lab instance $i"; $A ec2 start-instances $P --instance-ids $i >/dev/null || true
done
deadline=$(( $(date +%s) + 1500 ))
until [ "$($K get nodes -l lab=pg-maz -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c True)" -ge 3 ] && \
      [ "$($K get nodes -l lab=pg-maz --no-headers | wc -l)" = 3 ]; do
  [ $(date +%s) -lt $deadline ] || die "lab nodes not back to 3 Ready in 25 min"; sleep 10; done
until [ "$($KN get cluster $C -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ] && \
      [ "$($KN get cluster $C -o jsonpath='{.status.readyInstances}')" = "$($KN get cluster $C -o jsonpath='{.spec.instances}')" ]; do
  [ $(date +%s) -lt $deadline ] || die "cluster $C not healthy in 25 min"; sleep 5; done
# CNPG "healthy" + readyInstances can be true while a replica loops on a diverged timeline ("forked off"): require every
# replica to be streaming in pg_stat_replication on the primary (found 2026-12-06: lab-b-3 diverged, cluster said 3/3)
want=$(( $($KN get cluster $C -o jsonpath='{.spec.instances}') - 1 ))
if [ $want -gt 0 ]; then
  # a replica that streamed WAL from the thawed old primary is on a dead branch and CNPG does not rewind replicas:
  # re-clone it (delete PVC + pod; CNPG re-creates it with pg_basebackup) and record that we did
  pp=$(primary_pod)
  for p in $($KN get pods -l cnpg.io/cluster=$C -o jsonpath='{range .items[*]}{.metadata.name} {end}'); do
    [ "$p" = "$pp" ] && continue
    if [ "$($KN logs $p -c postgres --since=2m 2>/dev/null | grep -c 'forked off current database system timeline')" -ge 3 ]; then
      log "replica $p is on a diverged timeline: re-cloning it"; $KN delete pvc $p --wait=false >/dev/null; $KN delete pod $p >/dev/null
    fi
  done
  sdl=$(( $(date +%s) + 600 ))
  until [ "$($KN exec $(primary_pod) -c postgres -- psql -XAtc "select count(*) from pg_stat_replication where state='streaming'" 2>/dev/null)" = "$want" ]; do
    [ $(date +%s) -lt $sdl ] || die "$C: not all $want replicas streaming after 10 min (diverged replica? see pg_stat_replication)"; sleep 5; done
fi
VOLS=$($K get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="pg-maz-lab")]}{.spec.csi.volumeHandle} {end}')
if [ -n "$VOLS" ]; then  # multi-AZ volumes must be in-sync; single-AZ volumes report None
  until [ -z "$($A ec2 describe-volume-status $P --volume-ids $VOLS --query 'VolumeStatuses[].MultiAvailabilityZoneStatusDetails.ReplicationDataState' --output text | tr '\t' '\n' | grep -vE '^(in-sync|None)?$')" ]; do
    [ $(date +%s) -lt $deadline ] || die "multi-AZ volumes not in-sync in 25 min"; sleep 10; done
fi
$KN exec ledger -- psql -h $C-rw -qAtc "TRUNCATE ledger" >/dev/null
log "reset done: 3 lab nodes Ready, $C healthy, all replicas streaming, volumes in-sync, ledger empty"
