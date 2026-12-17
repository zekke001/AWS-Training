#!/usr/bin/env bash
# Paso 4 de la demo. Ejecutar en AWS CloudShell con Bash.
set -euo pipefail
export AWS_PAGER=""
region=us-east-1
cluster=eks-cats-demo
group=cats-workers
instance_type=t3.medium
ami=AL2023_x86_64_STANDARD
selector="eks.amazonaws.com/nodegroup=$group"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cli() { aws --region "$region" "$@"; }
die() { echo "[PENDIENTE] $*" >&2; exit 1; }
k() { kubectl --context "$cluster" --request-timeout=25s "$@"; }
stack_value() { jq -er --arg key "$2" '.Stacks[0].Outputs[] | select(.OutputKey==$key) | .OutputValue' "$1"; }
describe_group() { cli eks describe-nodegroup --cluster-name "$cluster" --nodegroup-name "$group" --output json; }
diagnostics() {
  echo "Estado y problemas detectados por EKS:"
  describe_group | jq '.nodegroup | {status,health,resources}' || :
  cli eks describe-addon --cluster-name "$cluster" --addon-name eks-pod-identity-agent \
    --query 'addon.{Estado:status,Problemas:health.issues}' --output json || :
  k get nodes -l "$selector" -o wide || :
  k -n kube-system get pods -o wide || :
}

cli cloudformation describe-stacks --stack-name eks-cats-demo-network --output json > "$work/net"
cli cloudformation describe-stacks --stack-name eks-cats-demo-iam --output json > "$work/iam"
sub_a=$(stack_value "$work/net" SubnetAId)
sub_b=$(stack_value "$work/net" SubnetBId)
vpc=$(stack_value "$work/net" VpcId)
role=$(stack_value "$work/iam" NodeRoleArn)
cli eks describe-cluster --name "$cluster" --output json > "$work/cluster"
jq -e --arg v "$vpc" '.cluster | .status=="ACTIVE" and .resourcesVpcConfig.vpcId==$v' "$work/cluster" >/dev/null ||
  die "Comprueba el estado del clúster y su VPC."
cli ec2 describe-subnets --subnet-ids "$sub_a" "$sub_b" --output json > "$work/subnets"
jq -e --arg v "$vpc" '(.Subnets|length)==2 and ([.Subnets[].AvailabilityZone]|unique|length)==2 and
  all(.Subnets[]; .VpcId==$v and .MapPublicIpOnLaunch==true)' "$work/subnets" >/dev/null ||
  die "Comprueba las AZ y la asignación de IPv4 pública de las subredes."
cli eks update-kubeconfig --name "$cluster" --alias "$cluster"
k get namespaces >/dev/null || die "Revisa la identidad de la sesión y la IP /32 autorizada en el paso 3."
cli eks describe-addon --cluster-name "$cluster" --addon-name eks-pod-identity-agent \
  --query addon.status --output text

# Un grupo existente puede haber escalado a tres. La reejecución conserva su tamaño.
if ! describe_group > "$work/group" 2>"$work/error"; then
  grep -Fq 'ResourceNotFoundException' "$work/error" || { cat "$work/error" >&2; exit 1; }
  echo "Creando $group: dos EC2 On-Demand $instance_type, máximo tres."
  if ! cli eks create-nodegroup --cluster-name "$cluster" --nodegroup-name "$group" \
      --subnets "$sub_a" "$sub_b" --node-role "$role" --ami-type "$ami" --instance-types "$instance_type" \
      --capacity-type ON_DEMAND --scaling-config minSize=2,desiredSize=2,maxSize=3 \
      --tags "Project=$cluster" --query nodegroup.status --output text 2>"$work/error"; then
    grep -Fq ResourceInUseException "$work/error" || { cat "$work/error" >&2; exit 1; }
  fi
  describe_group > "$work/group"
fi
jq -e --arg a "$sub_a" --arg b "$sub_b" --arg r "$role" --arg c "$cluster" --arg t "$instance_type" --arg ami "$ami" '
  .nodegroup | .clusterName==$c and .tags.Project==$c and .nodeRole==$r and .amiType==$ami and
  .capacityType=="ON_DEMAND" and .instanceTypes==[$t] and (.subnets|sort)==([$a,$b]|sort) and
  .scalingConfig.minSize==2 and .scalingConfig.maxSize==3' "$work/group" >/dev/null ||
  die "El grupo existente tiene una configuración diferente de la prevista."
echo "Esperando a que EKS indique ACTIVE para $group..."
if ! cli eks wait nodegroup-active --cluster-name "$cluster" --nodegroup-name "$group"; then
  diagnostics; die "El grupo aún no está ACTIVE. Consulta health.issues arriba."
fi
describe_group > "$work/group"
asg=$(jq -er '.nodegroup.resources.autoScalingGroups | select(length==1) | .[0].name' "$work/group")
desired=$(jq -er '.nodegroup.scalingConfig.desiredSize' "$work/group")
# El rol preparado en el paso 3 limita los cambios de capacidad con estas dos etiquetas.
cli autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --output json > "$work/asg"
for key_value in "k8s.io/cluster-autoscaler/enabled=true" "k8s.io/cluster-autoscaler/$cluster=owned"; do
  key=${key_value%=*}
  value=${key_value##*=}
  if ! jq -e --arg k "$key" --arg v "$value" 'any(.AutoScalingGroups[0].Tags[]?; .Key==$k and .Value==$v)' "$work/asg" >/dev/null; then
    cli autoscaling create-or-update-tags --tags "ResourceId=$asg,ResourceType=auto-scaling-group,Key=$key,Value=$value,PropagateAtLaunch=false"
  fi
done

# Comprobar Ready y el agente en cada nodo del grupo, incluso si hay otros grupos en el clúster.
echo "Esperando $desired nodos Ready y un pod de Pod Identity listo en cada uno..."
ready=false
for attempt in {1..60}; do
  k get nodes -l "$selector" -o json > "$work/nodes"
  k -n kube-system get pods -o json > "$work/pods"
  if jq -e --argjson count "$desired" --slurpfile pods "$work/pods" '
    [.items[] | select(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True"))] as $nodes |
    [$pods[0].items[] | select(.metadata.deletionTimestamp==null and
      any(.metadata.ownerReferences[]?; .kind=="DaemonSet" and .name=="eks-pod-identity-agent") and
      any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .spec.nodeName] as $agents |
    ($nodes|length)==$count and ([$nodes[].metadata.name]-$agents|length)==0' "$work/nodes" >/dev/null; then
    ready=true
    break
  fi
  sleep 10
done
if [[ "$ready" != true ]]; then diagnostics; die "Revisa el estado de los nodos y los pods de kube-system."; fi

# Cruzar los nodos Ready con las instancias EC2 reales mediante spec.providerID.
mapfile -t ids < <(jq -r '.items[] | select(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True")) |
  .spec.providerID | split("/")[-1]' "$work/nodes")
cli ec2 describe-instances --instance-ids "${ids[@]}" --output json > "$work/ec2"
jq -r '.Reservations[].Instances[] | [.InstanceId,.Placement.AvailabilityZone,.PrivateIpAddress,(.PublicIpAddress // "sin IPv4 pública")] | @tsv' \
  "$work/ec2" | { printf 'INSTANCIA\tAZ\tIPv4 PRIVADA\tIPv4 PÚBLICA\n'; cat; }
jq -e --argjson n "$desired" --arg v "$vpc" --arg g "$asg" '
  [.Reservations[].Instances[]] | length==$n and all(.[];
    .State.Name=="running" and .VpcId==$v and (.PublicIpAddress|type)=="string" and
    any(.Tags[]?; .Key=="aws:autoscaling:groupName" and .Value==$g))' "$work/ec2" >/dev/null ||
  die "Alguna instancia carece de IPv4 pública o no coincide con el grupo esperado."
if ! cli eks wait addon-active --cluster-name "$cluster" --addon-name eks-pod-identity-agent; then
  diagnostics; die "Consulta los problemas que EKS indica para el add-on."
fi
k get nodes -l "$selector" -o wide
printf 'NODEGROUP=%s\nASG=%s\nNODOS_READY=%s\n' "$group" "$asg" "$desired"
echo '[OK] Workers Ready, IPv4 públicas y Pod Identity verificados.'
