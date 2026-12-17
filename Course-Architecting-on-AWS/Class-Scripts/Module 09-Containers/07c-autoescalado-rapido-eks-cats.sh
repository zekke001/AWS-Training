#!/usr/bin/env bash
# AWS CloudShell. Demostración 2 → 3 → 2. Objetivo de reducción: 360 s desde la retirada de la carga.
set -euo pipefail
export AWS_PAGER=""
cluster=eks-cats-demo
group=cats-workers
ns=cats-demo
region=us-east-1
work=$(mktemp -d)
load=""
k() { kubectl --context "$cluster" --request-timeout=30s -n "$ns" "$@"; }
remove_load() {
  if [[ -n "$load" ]]; then
    k delete "$load" --ignore-not-found --wait=false || { echo "Para retirar la carga: kubectl --context $cluster -n $ns delete $load" >&2; return 1; }
    load=""
  fi
}
ca=cluster-autoscaler-aws-cluster-autoscaler
sys() { kubectl --context "$cluster" -n kube-system "$@"; }
restore=false
cleanup() {
  local result=$?
  trap - EXIT
  remove_load || result=1
  if [[ "$restore" == true ]]; then
    if sys patch deploy "$ca" --type=json --patch-file "$work/restore.json" &&
       sys rollout status deploy/"$ca" --timeout=2m; then
      echo "Configuración anterior del autoscaler restaurada."
    else
      echo "Revisa el Deployment. Parche de recuperación guardado en $work/restore.json." >&2
      exit 1
    fi
  fi
  rm -rf -- "$work"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cli() { aws --region "$region" "$@"; }

asg=$(cli eks describe-nodegroup --cluster-name "$cluster" --nodegroup-name "$group" --query 'nodegroup.resources.autoScalingGroups[0].name' --output text)
tg=$(k get targetgroupbindings.elbv2.k8s.aws -o json | jq -er '[.items[] | select(.spec.serviceRef.name=="containerofcats") | .spec.targetGroupARN] | select(length==1) | .[0]')
dns=$(k get ingress containerofcats -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
url="http://$dns/"
snapshot() {
  local target=$1
  cli autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --output json > "$work/asg" || return 2
  k get nodes -l "eks.amazonaws.com/nodegroup=$group" -o json > "$work/nodes" || return 2
  k get pods -l app=containerofcats -o json > "$work/cats" || return 2
  cli elbv2 describe-target-health --target-group-arn "$tg" --output json > "$work/targets" || return 2
  jq -nr --argjson target "$target" --slurpfile nodes "$work/nodes" --slurpfile cats "$work/cats" --slurpfile targets "$work/targets" --slurpfile asg "$work/asg" '
    def ready: .metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True");
    $asg[0].AutoScalingGroups[0] as $g |
    [$nodes[0].items[] | select(ready)] as $n |
    [$cats[0].items[] | select(ready) | .spec.nodeName] as $p |
    [$targets[0].TargetHealthDescriptions[] | select(.TargetHealth.State=="healthy") | .Target.Id] as $h |
    "ASG deseado=\($g.DesiredCapacity) | nodos Ready=\($n|length) | pods cats Ready=\($p|length) | destinos healthy=\($h|length)",
    (if ($g.DesiredCapacity==$target and ($g.Instances|length)==$target and ($n|length)==$target and
         ($p|sort)==([$n[].metadata.name]|sort) and ($h|sort)==([$n[].spec.providerID|split("/")[-1]]|sort))
     then "OK" else "WAIT" end)' > "$work/state" || return 2
  head -1 "$work/state"
  grep -qx OK "$work/state"
}
wait_for() {
  local target=$1 minutes=$2 deadline=$((SECONDS+60*$2)) rc
  until snapshot "$target"; do
    rc=$?
    if (( rc==2 || SECONDS>=deadline )); then
      k get pods -o wide || :
      kubectl --context "$cluster" -n kube-system get configmap cluster-autoscaler-status -o jsonpath='{.data.status}' || :
      return 1
    fi
    sleep 5
  done
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 12 "$url")
  [[ "$code" == 200 ]] || { echo "ALB devolvió HTTP $code"; return 1; }
  echo "HTTP=200 con $target workers."
}
echo "Comprobando el punto de partida..."
if snapshot 2; then
  baseline=true
else
  rc=$?
  (( rc == 1 )) || { echo "No se pudo consultar el estado inicial." >&2; exit "$rc"; }
  jq -e '.AutoScalingGroups[0] | .MinSize==2 and .MaxSize==3 and
    (.DesiredCapacity==2 or .DesiredCapacity==3)' "$work/asg" >/dev/null ||
    { echo "Revisa los límites del grupo cats-workers (mínimo 2, máximo 3)." >&2; exit 1; }
  baseline=false
  echo "Preparación: esperando la convergencia a dos workers antes de crear la carga."
fi
# Identificar únicamente Deployments temporales creados por los scripts 07 y 07b.
k get deployments -o json > "$work/deployments"
jq -r '.items[] | select(.metadata.generateName=="cats-scale-test-" and
  (.metadata.name|startswith("cats-scale-test-")) and
  (.spec.selector.matchLabels.app // "" | startswith("cats-test-")) and
  .spec.template.spec.nodeSelector["eks.amazonaws.com/nodegroup"]=="cats-workers" and
  (.spec.template.spec.containers|length)==1 and
  .spec.template.spec.containers[0].name=="test" and
  .spec.template.spec.containers[0].image=="registry.k8s.io/pause:3.10") |
  .metadata.name' "$work/deployments" > "$work/old-tests"
# El chart puede colocar las opciones en command o en args. Conservar el resto
# y usar una precondición JSON Patch para detectar ediciones concurrentes.
sys get deploy "$ca" -o json > "$work/ca.json"
python3 - "$work" <<'PYTHON'
import json,sys
from pathlib import Path
d=Path(sys.argv[1])
containers=json.loads((d/'ca.json').read_text())['spec']['template']['spec']['containers']
i,container=next((i,c) for i,c in enumerate(containers) if 'cluster-autoscaler:' in c['image'])
field=next(key for key in ('args','command') if any(x.startswith('--') for x in container.get(key,[])))
original=container[field]
settings={'scale-down-delay-after-add':'30s','scale-down-unneeded-time':'30s','scan-interval':'5s'}
new=[v for v in original if v.split('=',1)[0].removeprefix('--') not in settings]
new.extend('--'+k+'='+v for k,v in settings.items())
path=f'/spec/template/spec/containers/{i}/{field}'
def patch(name,old,new):
    ops=[{'op':'test','path':path,'value':old},{'op':'replace','path':path,'value':new}]
    (d/name).write_text(json.dumps(ops))
patch('fast.json',original,new)
patch('restore.json',new,original)
PYTHON
echo "Aplicando los tiempos rápidos antes de crear la carga..."
sys patch deploy "$ca" --type=json --patch-file "$work/fast.json"
restore=true
sys rollout status deploy/"$ca" --timeout=3m
if [[ "$baseline" == false || -s "$work/old-tests" ]]; then
  echo "Preparando el punto inicial de dos workers..."
  while IFS= read -r previous; do
    echo "Retirando el Deployment de prueba anterior: $previous"
    k delete deployment "$previous" --ignore-not-found --wait=true --timeout=90s
  done < "$work/old-tests"
  if ! wait_for 2 6; then
    echo "No se alcanzó la base de dos workers. Últimos mensajes del autoscaler:" >&2
    sys logs deployment/"$ca" --tail=40 || :
    exit 1
  fi
  echo "Base preparada. Comienza la prueba 2 → 3 → 2."
fi
test_label="cats-test-${work##*.}"
load=$(k create -o name -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  generateName: cats-scale-test-
  namespace: cats-demo
spec:
  replicas: 3
  selector:
    matchLabels: {app: $test_label}
  template:
    metadata:
      labels: {app: $test_label}
    spec:
      nodeSelector: {eks.amazonaws.com/nodegroup: cats-workers}
      terminationGracePeriodSeconds: 1
      automountServiceAccountToken: false
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchLabels: {app: $test_label}
              topologyKey: kubernetes.io/hostname
      containers:
        - name: test
          image: registry.k8s.io/pause:3.10
          resources:
            requests: {cpu: 10m, memory: 8Mi}
YAML
)
echo "Carga temporal: $load. Esperando el tercer nodo..."
wait_for 3 20
k rollout status "$load" --timeout=3m
k get pods -o wide
echo "Retirando la carga. Cluster Autoscaler decide cuándo reducir el grupo."
start=$SECONDS
# El límite cubre la eliminación de la carga, las consultas AWS/Kubernetes y HTTP.
export cluster group ns region work load asg tg url
export -f snapshot cli k wait_for remove_load
if timeout 360s bash -eu -o pipefail -c 'remove_load; wait_for 2 6'; then
  load=""
  echo "DESESCALADO_SEGUNDOS=$((SECONDS-start))"
else
  rc=$?
  if [[ "$rc" == 124 ]]; then
    echo "[FUERA DE PLAZO] No se verificó el retorno a dos workers en 360 segundos." >&2
  else
    echo "[PENDIENTE] Fallo durante la comprobación (código $rc)." >&2
  fi
  exit "$rc"
fi
echo '[OK] Autoescalado 2 → 3 → 2 verificado. La aplicación sigue publicada.'
