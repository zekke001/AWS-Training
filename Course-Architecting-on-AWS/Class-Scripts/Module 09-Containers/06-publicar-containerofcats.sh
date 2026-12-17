#!/usr/bin/env bash
# CloudShell, paso 6. Publica el sitio de demostración por HTTP en un ALB de Internet.
set -euo pipefail
export AWS_PAGER=""
region=us-east-1
cluster=eks-cats-demo
group=cats-workers
ns=cats-demo
app=containerofcats
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cli() { aws --region "$region" "$@"; }
k() { kubectl --context "$cluster" "$@"; }
kn() { k -n "$ns" "$@"; }
fail() {
  echo "[PENDIENTE] $*" >&2
  kn get pods -o wide || :
  kn get ingress,service || :
  kn get events --sort-by=.metadata.creationTimestamp | tail -15 || :
  k -n kube-system logs deployment/aws-load-balancer-controller --tail=15 || :
  exit 1
}
cli eks update-kubeconfig --name "$cluster" --alias "$cluster"
k get ingressclass alb -o json | jq -e '.spec.controller=="ingress.k8s.aws/alb"' >/dev/null ||
  { echo "Comprueba la clase alb y el controlador instalado en el paso 5." >&2; exit 1; }
cli eks describe-nodegroup --cluster-name "$cluster" --nodegroup-name "$group" --output json > "$work/group"
jq -e '.nodegroup.status=="ACTIVE"' "$work/group" >/dev/null
# Declaraciones idempotentes. Kubernetes conserva el NodePort asignado al Service.
cat > "$work/app.yaml" <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: cats-demo
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: containerofcats
  namespace: cats-demo
spec:
  selector:
    matchLabels: {app: containerofcats}
  template:
    metadata:
      labels: {app: containerofcats}
    spec:
      nodeSelector:
        eks.amazonaws.com/nodegroup: cats-workers
      automountServiceAccountToken: false
      containers:
        - name: containerofcats
          image: docker.io/zeke101/containerofcats@sha256:732c7745cb8377998359096a9a119ceb0b4dbf7faac6e5a123de56d8dfd5a9cd
          ports:
            - {name: http, containerPort: 80}
          readinessProbe:
            httpGet: {path: /, port: http}
            periodSeconds: 5
          resources:
            requests: {cpu: 25m, memory: 32Mi}
---
apiVersion: v1
kind: Service
metadata:
  name: containerofcats
  namespace: cats-demo
spec:
  type: NodePort
  externalTrafficPolicy: Local
  selector: {app: containerofcats}
  ports:
    - {name: http, protocol: TCP, port: 80, targetPort: http}
YAML
k apply -f "$work/app.yaml"
if ! kn rollout status "daemonset/$app" --timeout=6m; then fail "Revisa las descargas de Docker Hub y el readiness probe HTTP."; fi

# Verificar una copia Ready por cada nodo del grupo antes de crear el ALB.
k get nodes -l "eks.amazonaws.com/nodegroup=$group" -o json > "$work/nodes"
kn get pods -l "app=$app" -o json > "$work/pods"
jq -e --slurpfile nodes "$work/nodes" '
  [$nodes[0].items[] | select(.metadata.deletionTimestamp==null) | .metadata.name] as $expected |
  [$nodes[0].items[] | select(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .metadata.name] as $ready |
  [.items[] | select(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .spec.nodeName] as $pods |
  ($expected|length)>=2 and ($expected|sort)==($ready|sort) and ($expected|sort)==($pods|sort)' "$work/pods" >/dev/null ||
  fail "Los nodos y las copias Ready todavía no coinciden. Puedes repetir el script."
kn get pods -l "app=$app" -o wide
nodeport=$(kn get service "$app" -o jsonpath='{.spec.ports[0].nodePort}')
echo "NodePort asignado: $nodeport. Publicando el ALB en las subredes de la demo..."
# El controlador administrará los security groups del ALB y el acceso al NodePort.
subnets=$(jq -er '.nodegroup.subnets | select(length==2) | join(",")' "$work/group")
cat > "$work/ingress.yaml" <<YAML
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: containerofcats
  namespace: cats-demo
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/subnets: "$subnets"
    alb.ingress.kubernetes.io/ip-address-type: ipv4
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80}]'
    alb.ingress.kubernetes.io/inbound-cidrs: 0.0.0.0/0
    alb.ingress.kubernetes.io/target-type: instance
    alb.ingress.kubernetes.io/target-node-labels: eks.amazonaws.com/nodegroup=cats-workers
    alb.ingress.kubernetes.io/healthcheck-port: traffic-port
    alb.ingress.kubernetes.io/healthcheck-path: /
    alb.ingress.kubernetes.io/success-codes: '200'
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: containerofcats
                port: {number: 80}
YAML
kn apply -f "$work/ingress.yaml" || fail "No se pudo aplicar el Ingress."
dns=""
tg=""
for attempt in {1..60}; do
  dns=$(kn get ingress "$app" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
  tg=$(kn get targetgroupbindings.elbv2.k8s.aws -o json | jq -r --arg app "$app" '
    [.items[] | select(.spec.serviceRef.name==$app and .metadata.deletionTimestamp==null) |
     .spec.targetGroupARN | select(.!=null and .!="")] | if length==1 then .[0] else "" end')
  if [[ -n "$dns" && -n "$tg" ]]; then break; fi
  sleep 10
done
[[ -n "$dns" && -n "$tg" ]] || fail "EKS aún no muestra el DNS del ALB y su target group. Revisa los eventos del Ingress."

cli elbv2 describe-target-groups --target-group-arns "$tg" --output json > "$work/tg"
jq -e '.TargetGroups[0] | .TargetType=="instance" and .HealthCheckPath=="/" and .HealthCheckProtocol=="HTTP"' "$work/tg" >/dev/null ||
  fail "El tipo de destino o el health check del target group difiere de lo previsto."
alb=$(jq -er '.TargetGroups[0].LoadBalancerArns[0]' "$work/tg")
cli elbv2 describe-load-balancers --load-balancer-arns "$alb" --output json > "$work/alb"
jq -e --arg dns "$dns" '.LoadBalancers[0] | .DNSName==$dns and .Type=="application" and .Scheme=="internet-facing"' "$work/alb" >/dev/null ||
  fail "El ALB que indica AWS no coincide con el Ingress."
echo "Esperando destinos healthy en el puerto $nodeport..."
healthy=false
for attempt in {1..60}; do
  # Leer de nuevo los nodos por si el ASG reemplazó una instancia durante la creación.
  k get nodes -l "eks.amazonaws.com/nodegroup=$group" -o json > "$work/nodes"
  cli elbv2 describe-target-health --target-group-arn "$tg" --output json > "$work/health"
  if jq -e --slurpfile nodes "$work/nodes" --argjson port "$nodeport" '
    [$nodes[0].items[] | select(.metadata.deletionTimestamp==null) | .spec.providerID | split("/")[-1]] as $ids |
    [.TargetHealthDescriptions[] | select(.TargetHealth.State!="draining")] as $targets |
    ($ids|length)>=2 and ($ids|sort)==([$targets[].Target.Id]|sort) and
    all($targets[]; .Target.Port==$port and .TargetHealth.State=="healthy")' "$work/health" >/dev/null; then
    healthy=true
    break
  fi
  sleep 10
done
jq -r '.TargetHealthDescriptions[] | [.Target.Id,(.Target.Port|tostring),.TargetHealth.State,(.TargetHealth.Reason // "")] | @tsv' "$work/health"
[[ "$healthy" == true ]] || fail "Comprueba los códigos de salud de los destinos y las reglas de acceso al NodePort."
url="http://$dns/"
echo "Verificando HTTP en $url"
for attempt in {1..24}; do
  if code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 8 "$url") && [[ "$code" == 200 ]]; then
    printf 'DESTINOS_HEALTHY=%s\nNODEPORT=%s\nHTTP=200\nURL_APP=%s\n' \
      "$(jq '[.TargetHealthDescriptions[] | select(.TargetHealth.State=="healthy")] | length' "$work/health")" "$nodeport" "$url"
    echo '[OK] ContainerOfCats disponible a través del ALB público.'
    exit 0
  fi
  sleep 5
done
fail "El DNS $dns aún no ha respondido HTTP 200 desde CloudShell."
