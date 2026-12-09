#!/usr/bin/env bash
# observe.sh <run_dir> : 1 s timeline of every component; one line per CHANGE. Stops when <run_dir>/STOP exists.
source "$(dirname "$0")/lib.sh"; D=$1; OUT=$D/timeline.log; declare -A last
emit(){ local k=$1 v=$2; [ "${last[$k]:-}" != "$v" ] && { echo "$(ts) $(epoch) $k $v" >> "$OUT"; last[$k]=$v; }; return 0; }
VOLS=""; i=0
while [ ! -e "$D/STOP" ]; do
  emit nodes "$($K get nodes -l lab=pg-maz -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}={.status.conditions[?(@.type=="Ready")].status}{.spec.unschedulable}[{.spec.taints[*].key}] {end}' 2>&1 | sed 's/node.kubernetes.io\///g')"
  emit pods "$($KN get pods -l cnpg.io/cluster -o jsonpath='{range .items[*]}{.metadata.name}:{.status.phase}:{.status.conditions[?(@.type=="Ready")].status}:{.spec.nodeName}{.metadata.deletionTimestamp} {end}' 2>&1 | sed 's/.ec2.internal//g')"
  emit cluster "$($KN get cluster -o jsonpath='{range .items[*]}{.status.phase}|primary={.status.currentPrimary}|target={.status.targetPrimary}|tl={.status.timelineID}|ready={.status.readyInstances}/{.status.instances}{end}' 2>&1)"
  emit va "$($K get volumeattachments -o jsonpath='{range .items[*]}{.spec.source.persistentVolumeName}@{.spec.nodeName}:{.status.attached}{.metadata.deletionTimestamp} {end}' 2>&1 | tr ' ' '\n' | grep -F -f <($K get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="pg-maz-lab")]}{.metadata.name}{"\n"}{end}') | sed 's/.ec2.internal//g' | sort | tr '\n' ' ')"
  # AWS CLI calls are costly on the shared jump host: every 6 s during the first 10 min after the fault, else every 15 s
  ev=15; [ -s "$D/fault_ts" ] && [ $(( $(date +%s) - $(cut -d. -f1 "$D/fault_ts") )) -lt 600 ] && ev=6
  if [ $((i % ev)) = 0 ]; then
    VOLS=$($K get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="pg-maz-lab")]}{.spec.csi.volumeHandle} {end}')
    [ -n "$VOLS" ] && emit ebs "$($A ec2 describe-volumes $P --volume-ids $VOLS --query 'Volumes[].[VolumeId,AvailabilityZone,State,Attachments[0].InstanceId,Attachments[0].State]' --output text 2>&1 | tr '\t\n' ': ')"
    [ -n "$VOLS" ] && emit ebs_repl "$($A ec2 describe-volume-status $P --volume-ids $VOLS --query 'VolumeStatuses[].[VolumeId,MultiAvailabilityZoneStatusDetails.ReplicationDataState,MultiAvailabilityZoneStatusDetails.FailoverReadiness]' --output text 2>&1 | tr '\t\n' ': ')"
  fi
  i=$((i+1)); sleep 1
done
