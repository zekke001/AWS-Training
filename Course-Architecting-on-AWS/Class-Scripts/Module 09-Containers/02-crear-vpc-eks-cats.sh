#!/usr/bin/env bash
# AWS CloudShell. Crea y verifica la red del laboratorio en us-east-1.
set -euo pipefail
export AWS_PAGER=""
region=us-east-1
stack=eks-cats-demo-network
project=eks-cats-demo
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

cli() { aws --region "$region" "$@"; }

cat > "$tmp/network.yaml" <<'YAML'
AWSTemplateFormatVersion: '2010-09-09'
Description: Public network for the EKS cats classroom demo
Parameters:
  ZoneA: {Type: 'AWS::EC2::AvailabilityZone::Name'}
  ZoneB: {Type: 'AWS::EC2::AvailabilityZone::Name'}
Resources:
  Vpc:
    Type: AWS::EC2::VPC
    Properties:
      CidrBlock: 10.42.0.0/16
      EnableDnsHostnames: true
      EnableDnsSupport: true
      Tags: [{Key: Name, Value: eks-cats-demo-vpc}]
  InternetGateway:
    Type: AWS::EC2::InternetGateway
    Properties:
      Tags: [{Key: Name, Value: eks-cats-demo-igw}]
  GatewayAttachment:
    Type: AWS::EC2::VPCGatewayAttachment
    Properties: {VpcId: !Ref Vpc, InternetGatewayId: !Ref InternetGateway}
  PublicRoutes:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags: [{Key: Name, Value: eks-cats-demo-public}]
  InternetRoute:
    Type: AWS::EC2::Route
    DependsOn: GatewayAttachment
    Properties: {RouteTableId: !Ref PublicRoutes, DestinationCidrBlock: 0.0.0.0/0, GatewayId: !Ref InternetGateway}
  SubnetA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      AvailabilityZone: !Ref ZoneA
      CidrBlock: 10.42.1.0/24
      MapPublicIpOnLaunch: true
      Tags:
        - {Key: Name, Value: eks-cats-demo-public-a}
        - {Key: kubernetes.io/role/elb, Value: '1'}
  SubnetB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      AvailabilityZone: !Ref ZoneB
      CidrBlock: 10.42.2.0/24
      MapPublicIpOnLaunch: true
      Tags:
        - {Key: Name, Value: eks-cats-demo-public-b}
        - {Key: kubernetes.io/role/elb, Value: '1'}
  AssociateA:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref SubnetA, RouteTableId: !Ref PublicRoutes}
  AssociateB:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref SubnetB, RouteTableId: !Ref PublicRoutes}
Outputs:
  VpcId: {Value: !Ref Vpc}
  SubnetAId: {Value: !Ref SubnetA}
  SubnetBId: {Value: !Ref SubnetB}
  InternetGatewayId: {Value: !Ref InternetGateway}
  PublicRouteTableId: {Value: !Ref PublicRoutes}
YAML

# Si ya existe, se comprueba la red creada en la primera ejecución.
if cli cloudformation describe-stacks --stack-name "$stack" > "$tmp/stack.json" 2>"$tmp/error"; then
  if ! jq -e --arg p "$project" 'any(.Stacks[0].Tags[]?; .Key == "Project" and .Value == $p)' "$tmp/stack.json" >/dev/null; then
    echo "Existe otra pila con el nombre $stack. Comprueba su propietario." >&2; exit 1
  fi
  status=$(jq -r '.Stacks[0].StackStatus' "$tmp/stack.json")
  case "$status" in
    CREATE_IN_PROGRESS|CREATE_COMPLETE|UPDATE_COMPLETE) echo "Pila encontrada: $stack ($status).";;
    *) echo "La pila está en $status. Revisa sus eventos en CloudFormation." >&2; exit 1;;
  esac
elif grep -Fq 'does not exist' "$tmp/error"; then
  cli ec2 describe-availability-zones --filters Name=state,Values=available Name=zone-type,Values=availability-zone > "$tmp/zones.json"
  cli ec2 describe-instance-type-offerings --location-type availability-zone \
    --filters Name=instance-type,Values=t3.medium > "$tmp/offers.json"
  # Los nombres de AZ dependen de la cuenta. EKS excluye use1-az3 por ID.
  mapfile -t zones < <(jq -r --slurpfile offers "$tmp/offers.json" '
    [$offers[0].InstanceTypeOfferings[].Location] as $available |
    [.AvailabilityZones[] | select(.ZoneId != "use1-az3") | .ZoneName |
      select(. as $zone | $available | index($zone) != null)] | unique | .[:2][]' "$tmp/zones.json")
  if (( ${#zones[@]} < 2 )); then echo "Se requieren dos AZ compatibles con EKS y t3.medium." >&2; exit 1; fi
  echo "Creando $stack en $region, zonas ${zones[*]}."
  cli cloudformation create-stack --stack-name "$stack" --template-body "file://$tmp/network.yaml" \
    --parameters "ParameterKey=ZoneA,ParameterValue=${zones[0]}" "ParameterKey=ZoneB,ParameterValue=${zones[1]}" \
    --tags "Key=Project,Value=$project"
  status=CREATE_IN_PROGRESS
else
  cat "$tmp/error" >&2; exit 1
fi

if [[ "$status" == CREATE_IN_PROGRESS ]]; then
  if ! cli cloudformation wait stack-create-complete --stack-name "$stack"; then
    cli cloudformation describe-stack-events --stack-name "$stack" \
      --query "StackEvents[?ResourceStatus=='CREATE_FAILED'].[LogicalResourceId,ResourceStatusReason]" --output table
    exit 1
  fi
fi
cli cloudformation describe-stacks --stack-name "$stack" > "$tmp/stack.json"
output() { jq -er --arg key "$1" '.Stacks[0].Outputs[] | select(.OutputKey == $key) | .OutputValue' "$tmp/stack.json"; }
vpc=$(output VpcId)
sub_a=$(output SubnetAId)
sub_b=$(output SubnetBId)
rt=$(output PublicRouteTableId)
igw=$(output InternetGatewayId)

cli ec2 describe-subnets --subnet-ids "$sub_a" "$sub_b" > "$tmp/subnets.json"
cli ec2 describe-route-tables --route-table-ids "$rt" > "$tmp/routes.json"
if ! jq -e --arg v "$vpc" '
    (.Subnets | length == 2) and ([.Subnets[].AvailabilityZone] | unique | length == 2) and
    all(.Subnets[]; .VpcId == $v and .State == "available" and .MapPublicIpOnLaunch and
      any(.Tags[]?; .Key == "kubernetes.io/role/elb" and .Value == "1"))' "$tmp/subnets.json" >/dev/null ||
   ! jq -e --arg a "$sub_a" --arg b "$sub_b" --arg g "$igw" --arg v "$vpc" '
    .RouteTables[0] | .VpcId == $v and
    any(.Routes[]; .DestinationCidrBlock == "0.0.0.0/0" and .GatewayId == $g and .State == "active") and
    ([$a,$b] - [.Associations[].SubnetId] | length == 0)' "$tmp/routes.json" >/dev/null; then
  echo "La red no cumple la configuración prevista. Revisa las subredes y la tabla de rutas." >&2; exit 1
fi
jq -r '.Subnets[] | [.SubnetId,.AvailabilityZone,.CidrBlock] | @tsv' "$tmp/subnets.json"
printf 'VPC_ID=%s\nSUBNET_A=%s\nSUBNET_B=%s\nROUTE_TABLE_ID=%s\nIGW_ID=%s\n' "$vpc" "$sub_a" "$sub_b" "$rt" "$igw"
echo "[OK] Red validada para EKS."
