#!/usr/bin/env bash
# Paso 3. Ejecutar en AWS CloudShell. El clúster activo genera cargos de EKS.
set -euo pipefail
export AWS_PAGER=""
region=us-east-1
cluster=eks-cats-demo
network_stack=eks-cats-demo-network
iam_stack=eks-cats-demo-iam
version=1.37
lbc_version=v3.6.3
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cli() { aws --region "$region" "$@"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# Solo la ausencia explícita de un recurso permite crearlo tras una consulta fallida.
lookup() {
  local missing=$1 destination=$2
  shift 2
  if cli "$@" --output json > "$destination" 2>"$work/error"; then return 0; fi
  if grep -Fq "$missing" "$work/error"; then return 1; fi
  cat "$work/error" >&2
  exit 1
}

echo "Leyendo la red y la identidad de la sesión..."
cli sts get-caller-identity --query Arn --output text
cli cloudformation describe-stacks --stack-name "$network_stack" --output json > "$work/network"
out() { jq -er --arg key "$2" '.Stacks[0].Outputs[] | select(.OutputKey==$key) | .OutputValue' "$1"; }
vpc=$(out "$work/network" VpcId)
sub_a=$(out "$work/network" SubnetAId)
sub_b=$(out "$work/network" SubnetBId)
# CloudShell usa una IP de salida pública que puede cambiar al abrir otra sesión.
source_ip=$(curl -4fsS --retry 2 --max-time 10 https://checkip.amazonaws.com)
cidr=$(python3 -c 'import ipaddress,sys; print(str(ipaddress.IPv4Address(sys.argv[1].strip()))+"/32")' "$source_ip")
printf 'VPC=%s  SUBREDES=%s,%s  ACCESO_API=%s\n' "$vpc" "$sub_a" "$sub_b" "$cidr"

if lookup "does not exist" "$work/previous" cloudformation describe-stacks --stack-name "$iam_stack"; then
  jq -e --arg c "$cluster" 'any(.Stacks[0].Tags[]?; .Key=="Project" and .Value==$c)' "$work/previous" >/dev/null ||
    die "La pila IAM existente no lleva la etiqueta de esta demo."
fi
# La política versionada coincide con la versión del controlador prevista para el paso 5.
curl -fsSL --retry 2 --max-time 45 \
  "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/$lbc_version/docs/install/iam_policy.json" \
  -o "$work/lbc.json"
python3 - "$work" "$cluster" "$region" <<'PY'
import json, sys
from pathlib import Path
directory = Path(sys.argv[1])
cluster, region = sys.argv[2:]
policy = json.loads((directory / 'lbc.json').read_text())
assert isinstance(policy['Statement'], list) and policy['Statement'], 'Política del controlador vacía'
resources, outputs = {}, {}
def role(name, service, policies=(), account=None, inline=None):
    trust = {'Effect':'Allow', 'Principal':{'Service':service}, 'Action':['sts:AssumeRole']}
    if account:
        trust['Action'].append('sts:TagSession')
        trust['Condition'] = {'StringEquals':{
            'aws:RequestTag/eks-cluster-arn':{'Fn::Sub':f'arn:aws:eks:{region}:${{AWS::AccountId}}:cluster/{cluster}'},
            'aws:RequestTag/kubernetes-namespace':'kube-system',
            'aws:RequestTag/kubernetes-service-account':account}}
    props = {'AssumeRolePolicyDocument':{'Version':'2012-10-17','Statement':[trust]}}
    if policies:
        props['ManagedPolicyArns'] = ['arn:aws:iam::aws:policy/'+p for p in policies]
    if inline:
        props['Policies'] = [{'PolicyName':name+'Permissions','PolicyDocument':inline}]
    resources[name] = {'Type':'AWS::IAM::Role', 'Properties':props}
    outputs[name+'Arn'] = {'Value':{'Fn::GetAtt':[name,'Arn']}}
role('ClusterRole','eks.amazonaws.com',['AmazonEKSClusterPolicy'])
role('NodeRole','ec2.amazonaws.com',['AmazonEKSWorkerNodePolicy','AmazonEC2ContainerRegistryPullOnly'])
role('CniRole','pods.eks.amazonaws.com',['AmazonEKS_CNI_Policy'],account='aws-node')
resources['LoadBalancerPolicy'] = {'Type':'AWS::IAM::ManagedPolicy','Properties':{'PolicyDocument':policy}}
role('LoadBalancerRole','pods.eks.amazonaws.com',account='aws-load-balancer-controller')
resources['LoadBalancerRole']['Properties']['ManagedPolicyArns'] = [{'Ref':'LoadBalancerPolicy'}]
read = ['autoscaling:Describe'+suffix for suffix in
        ('AutoScalingGroups','AutoScalingInstances','LaunchConfigurations','ScalingActivities','Tags')]
read += ['ec2:DescribeImages','ec2:DescribeInstanceTypes','ec2:DescribeLaunchTemplateVersions',
         'ec2:GetInstanceTypesFromInstanceRequirements','eks:DescribeNodegroup']
tags = {'aws:ResourceTag/k8s.io/cluster-autoscaler/enabled':'true',
        'aws:ResourceTag/k8s.io/cluster-autoscaler/'+cluster:'owned'}
role('AutoscalerRole','pods.eks.amazonaws.com',account='cluster-autoscaler',inline={
    'Version':'2012-10-17','Statement':[
        {'Effect':'Allow','Action':read,'Resource':'*'},
        {'Effect':'Allow','Action':['autoscaling:SetDesiredCapacity','autoscaling:TerminateInstanceInAutoScalingGroup'],
         'Resource':'*','Condition':{'StringEquals':tags}}]})
template = {'AWSTemplateFormatVersion':'2010-09-09','Resources':resources,'Outputs':outputs}
(directory / 'iam.json').write_text(json.dumps(template))
PY
echo "Creando o comprobando los cinco roles IAM..."
cli cloudformation deploy --stack-name "$iam_stack" --template-file "$work/iam.json" \
  --capabilities CAPABILITY_IAM --tags "Project=$cluster" --no-fail-on-empty-changeset
cli cloudformation describe-stacks --stack-name "$iam_stack" --output json > "$work/iam"
cluster_role=$(out "$work/iam" ClusterRoleArn)
node_role=$(out "$work/iam" NodeRoleArn)

if lookup ResourceNotFoundException "$work/cluster" eks describe-cluster --name "$cluster"; then
  jq -e --arg c "$cluster" --arg v "$vpc" --arg a "$sub_a" --arg b "$sub_b" --arg r "$cluster_role" '
    .cluster | .tags.Project==$c and .roleArn==$r and .resourcesVpcConfig.vpcId==$v and
    (.resourcesVpcConfig.subnetIds|sort)==([$a,$b]|sort)' "$work/cluster" >/dev/null ||
    die "El clúster existente no coincide con esta demo."
else
  echo "Creando el plano de control EKS $version. Puedes consultar su estado en la consola EKS."
  cli eks create-cluster --name "$cluster" --kubernetes-version "$version" --role-arn "$cluster_role" \
    --resources-vpc-config "subnetIds=$sub_a,$sub_b,endpointPrivateAccess=true,endpointPublicAccess=true,publicAccessCidrs=$cidr" \
    --access-config authenticationMode=API,bootstrapClusterCreatorAdminPermissions=true \
    --tags "Project=$cluster" --query 'cluster.status' --output text
fi
echo "Esperando a que EKS indique ACTIVE..."
cli eks wait cluster-active --name "$cluster"
cli eks describe-cluster --name "$cluster" --output json > "$work/cluster"
# Si cambió la IP de CloudShell, renovar el /32 antes de llamar a kubectl.
if ! jq -e --arg cidr "$cidr" '.cluster.resourcesVpcConfig |
    .endpointPrivateAccess and .endpointPublicAccess and .publicAccessCidrs==[$cidr]' "$work/cluster" >/dev/null; then
  update=$(cli eks update-cluster-config --name "$cluster" \
    --resources-vpc-config "endpointPrivateAccess=true,endpointPublicAccess=true,publicAccessCidrs=$cidr" \
    --query update.id --output text)
  echo "Actualizando el acceso de la sesión de CloudShell..."
  for attempt in {1..120}; do
    result=$(cli eks describe-update --name "$cluster" --update-id "$update" --query update.status --output text)
    case "$result" in
      Successful) break;;
      Failed|Cancelled) die "EKS devolvió $result para la actualización $update.";;
    esac
    sleep 10
  done
  [[ "$result" == Successful ]] || die "Actualización pendiente: $update. Puedes volver a ejecutar el script."
fi
cli eks update-kubeconfig --name "$cluster" --alias "$cluster"
kubectl --context "$cluster" --request-timeout=30s get namespaces

# Las asociaciones se pueden crear antes de la existencia de las service accounts.
bind_role() {
  local sa=$1 role_key=$2 role id actual
  role=$(out "$work/iam" "$role_key")
  id=$(cli eks list-pod-identity-associations --cluster-name "$cluster" --namespace kube-system \
    --service-account "$sa" --query 'associations[0].associationId' --output text)
  if [[ "$id" == None || -z "$id" ]]; then
    cli eks create-pod-identity-association --cluster-name "$cluster" --namespace kube-system \
      --service-account "$sa" --role-arn "$role" --query association.associationId --output text
  else
    actual=$(cli eks describe-pod-identity-association --cluster-name "$cluster" --association-id "$id" --query association.roleArn --output text)
    [[ "$actual" == "$role" ]] || die "La asociación existente para $sa usa otro rol."
  fi
}
bind_role aws-node CniRoleArn
bind_role cluster-autoscaler AutoscalerRoleArn
bind_role aws-load-balancer-controller LoadBalancerRoleArn
if ! lookup ResourceNotFoundException "$work/agent" eks describe-addon --cluster-name "$cluster" --addon-name eks-pod-identity-agent; then
  cli eks create-addon --cluster-name "$cluster" --addon-name eks-pod-identity-agent --query addon.status --output text
fi
echo "El agente de Pod Identity se verificará en los workers del paso 4."
cli eks describe-cluster --name "$cluster" --query 'cluster.{Cluster:name,Version:version,Estado:status,VPC:resourcesVpcConfig.vpcId,SecurityGroup:resourcesVpcConfig.clusterSecurityGroupId}' --output table
printf 'NODE_ROLE_ARN=%s\n' "$node_role"
echo '[OK] Plano de control accesible y roles preparados.'
