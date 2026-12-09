# Shared settings and guards. Every script sources this. a sandbox account ONLY: the guards refuse any other account or context.
set -euo pipefail
CTX=${LAB_CTX:?set LAB_CTX to your sandbox kubectl context}; NS=${LAB_NS:-pg-maz-lab}; ACCT=${LAB_ACCOUNT:?set LAB_ACCOUNT to the sandbox AWS account id}
K="kubectl --context $CTX"; KN="$K -n $NS"
A=${AWS_BIN:-$HOME/.local/bin/aws}; P="--profile ${LAB_AWS_PROFILE:-default} --region ${LAB_REGION:-us-east-1}"
LAB=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
die(){ echo "REFUSING/ABORT: $*" >&2; exit 1; }
ts(){ date -u +%FT%T.%3NZ; }
epoch(){ date +%s.%3N; }
log(){ echo "$(ts) $*"; }
guard(){
  [ "$($A sts get-caller-identity $P --query Account --output text 2>/dev/null)" = "$ACCT" ] || die "AWS profile is not the sandbox account $ACCT (or the session expired)"
  $K get ns kube-system >/dev/null 2>&1 || die "kubectl context $CTX not usable (session expired?)"
  [ "$($K get nodes -l lab=pg-maz -o name | wc -l)" -ge 1 ] || die "no lab nodes (label lab=pg-maz) in $CTX"
}
lab_node(){  # refuse anything that is not a lab node
  [ "$($K get node "$1" -o jsonpath='{.metadata.labels.lab}' 2>/dev/null)" = pg-maz ] || die "$1 is not a lab node (lab=pg-maz)"
}
instance_of(){ $K get node "$1" -o jsonpath='{.spec.providerID}' | grep -oE 'i-[0-9a-f]+'; }
# scoped to the cluster under test when C is set (two clusters can share the namespace)
primary_pod(){ $KN get pods -l cnpg.io/instanceRole=primary${C:+,cnpg.io/cluster=$C} -o jsonpath='{.items[0].metadata.name}'; }
node_of(){ $KN get pod "$1" -o jsonpath='{.spec.nodeName}'; }
ssm(){ # ssm <instance> <shell command> : fire and forget, prints command id
  $A ssm send-command $P --instance-ids "$1" --document-name AWS-RunShellScript --timeout-seconds ${SSM_TIMEOUT:-60} \
     --parameters "$(python3 -c 'import json,sys; print(json.dumps({"commands":[sys.argv[1]]}))' "$2")" --query Command.CommandId --output text
}
# seconds left on the AWS session (temporary credentials); a large number if the profile has no expiry
login_left(){ local e; e=$(awk -v p="[${LAB_AWS_PROFILE:-default}]" '$0==p{f=1;next} /^\[/{f=0} f&&/x_security_token_expires/{print $3}' ~/.aws/credentials 2>/dev/null)
  [ -n "$e" ] && echo $(( $(date -d "$e" +%s) - $(date +%s) )) || echo 999999; }
