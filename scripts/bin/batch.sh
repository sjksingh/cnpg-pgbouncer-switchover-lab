#!/usr/bin/env bash
# batch.sh <file> <stop_utc HH:MM> : runs each line "<path> <event> <n>" with prun.sh; starts no run after stop time
LAB=$(cd "$(dirname "$0")/.." && pwd); stop=$(date -u -d "today $2" +%s)
# a stop time just after midnight UTC, given before midnight, means tomorrow
[ $stop -lt $(( $(date +%s) - 43200 )) ] && stop=$(( stop + 86400 ))
while read -r p e n; do [ -z "$p" ] && continue
  [ $(date +%s) -lt $stop ] || { echo "$(date -u +%T) STOP TIME reached, not starting $p $e $n"; break; }
  grep -qP "\t$p\t$e\t$n\t" $LAB/results.tsv 2>/dev/null && { echo "skip done $p $e $n"; continue; }
  $LAB/bin/prun.sh $p $e $n </dev/null || { echo "$(date -u +%T) RUN FAILED $p $e $n rc=$?"; break; }
done < "$1"; echo "$(date -u +%T) BATCH END"
