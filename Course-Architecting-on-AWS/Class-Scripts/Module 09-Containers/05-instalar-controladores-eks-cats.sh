#!/usr/bin/env bash
# Paso 5: instalar los controladores sobre los workers existentes desde AWS CloudShell.
set -euo pipefail
export AWS_PAGER=""
cluster=eks-cats-demo
group=cats-workers
region=us-east-1
ns=kube-system
lbc=aws-load-balancer-controller
ca=cluster-autoscaler
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cli() { aws --region "$region" "$@"; }
k() { kubectl --context "$cluster" -n "$ns" "$@"; }
die() { echo "[PENDIENTE] $*" >&2; exit 1; }

echo "Comprobando EKS, el grupo y las identidades de los controladores..."
cli eks describe-cluster --name "$cluster" --output json > "$work/cluster"
minor=$(jq -er '.cluster | select(.status=="ACTIVE") | .version' "$work/cluster")
vpc=$(jq -er '.cluster.resourcesVpcConfig.vpcId' "$work/cluster")
cli eks describe-nodegroup --cluster-name "$cluster" --nodegroup-name "$group" --output json > "$work/group"
asg=$(jq -er '.nodegroup | select(.status=="ACTIVE") | .resources.autoScalingGroups[0].name' "$work/group")
cli autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --output json > "$work/asg"
jq -e --arg key "k8s.io/cluster-autoscaler/$cluster" '.AutoScalingGroups[0] |
  .MinSize==2 and .MaxSize==3 and any(.Tags[]; .Key==$key and .Value=="owned") and
  any(.Tags[]; .Key=="k8s.io/cluster-autoscaler/enabled" and .Value=="true")' "$work/asg" >/dev/null ||
  die "Revisa los límites y las dos etiquetas de autodetección del ASG en el paso 4."
cli eks update-kubeconfig --name "$cluster" --alias "$cluster"
k --request-timeout=20s get namespace "$ns" >/dev/null ||
  die "Revisa el acceso a la API de EKS desde esta sesión de CloudShell."
for sa in "$ca" "$lbc"; do
  association=$(cli eks list-pod-identity-associations --cluster-name "$cluster" --namespace "$ns" \
      --service-account "$sa" --query 'associations[0].associationId' --output text)
  [[ -n "$association" && "$association" != None ]] || die "Falta la asociación Pod Identity de $sa (paso 3)."
done

# Si CloudShell no tiene Helm, instalar el binario oficial en el directorio del usuario.
export PATH="$HOME/.local/bin:$PATH"
if ! command -v helm >/dev/null; then
  case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) die "Arquitectura de CloudShell desconocida.";; esac
  archive="helm-v4.3.3-linux-$arch.tar.gz"
  url="https://get.helm.sh/$archive"
  echo "Descargando Helm y comprobando su SHA-256..."
  curl -fsSL --retry 3 "$url" -o "$work/$archive"
  curl -fsSL --retry 3 "$url.sha256sum" -o "$work/checksum"
  hash=$(awk 'NR==1 {print $1}' "$work/checksum")
  [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]] || die "Checksum de Helm ilegible."
  (cd "$work"; printf '%s  %s\n' "$hash" "$archive" | sha256sum -c -)
  tar -xzf "$work/$archive" -C "$work" "linux-$arch/helm"
  install -d "$HOME/.local/bin"
  install -m 755 "$work/linux-$arch/helm" "$HOME/.local/bin/helm"
fi
helm version --short
# Un caché temporal mantiene los repositorios del usuario intactos.
export HELM_REPOSITORY_CONFIG="$work/repos.yaml" HELM_REPOSITORY_CACHE="$work/repos"
helm repo add cats-eks https://aws.github.io/eks-charts
helm repo add cats-autoscaler https://kubernetes.github.io/autoscaler

deploy() {
  local release=$1 chart=$2 version=$3
  shift 3
  if ! helm upgrade --install "$release" "$chart" --version "$version" --namespace "$ns" \
      --kube-context "$cluster" --wait --timeout 7m "$@"; then
    k get pods -l "app.kubernetes.io/instance=$release" -o wide || :
    k get events --sort-by=.metadata.creationTimestamp | tail -15 || :
    die "Revisa los eventos de $release y vuelve a ejecutar este paso."
  fi
}
echo "Instalando el controlador del ALB con la versión de su política IAM del paso 3..."
deploy "$lbc" "cats-eks/$lbc" 3.6.3 \
  --set-string clusterName="$cluster" --set-string region="$region" --set-string vpcId="$vpc" \
  --set serviceAccount.create=true --set-string serviceAccount.name="$lbc" --set replicaCount=2

# Helm devuelve los charts en orden de versión descendente. Solo usar imágenes
# estables cuya versión major.minor coincida con la del servidor Kubernetes.
helm search repo "cats-autoscaler/$ca" --versions --output json > "$work/charts"
chart_version=$(jq -r --arg m "$minor" --arg name "cats-autoscaler/$ca" '
  [.[] | select(.name==$name and (.app_version | ltrimstr("v") | startswith($m+".")) and
    (.app_version | test("^v?[0-9]+[.][0-9]+[.][0-9]+$")))] | first.version // empty' "$work/charts")
image_option=()
if [[ -z "$chart_version" ]]; then
  # Una imagen compatible puede haberse publicado antes de actualizar appVersion en el chart.
  chart_version=$(jq -er --arg name "cats-autoscaler/$ca" '[.[] | select(.name==$name)] | first.version' "$work/charts")
  curl -fsSL --retry 2 --max-time 40 https://registry.k8s.io/v2/autoscaling/cluster-autoscaler/tags/list -o "$work/images"
  image_tag=$(jq -r --arg m "$minor" '[.tags[] | select(startswith("v"+$m+".") and
    test("^v[0-9]+[.][0-9]+[.][0-9]+$"))] | sort_by(split(".")[-1]|tonumber) | last // empty' "$work/images")
  [[ -n "$image_tag" ]] || die "El registro oficial aún no muestra una imagen estable de Cluster Autoscaler $minor.x."
  image_option=(--set-string "image.tag=$image_tag")
fi
echo "Instalando Cluster Autoscaler para Kubernetes $minor (chart $chart_version)..."
deploy "$ca" "cats-autoscaler/$ca" "$chart_version" \
  --set-string cloudProvider=aws --set-string awsRegion="$region" \
  --set-string autoDiscovery.clusterName="$cluster" --set rbac.serviceAccount.create=true \
  --set-string rbac.serviceAccount.name="$ca" "${image_option[@]}"

# Obtener el nombre real de cada Deployment. Puede incluir prefijos/sufijos del chart.
k get deployments -o json > "$work/deployments"
deployment_for() {
  jq -er --arg name "$1" '[.items[] | select(.metadata.annotations["meta.helm.sh/release-name"]==$name and
    .spec.template.spec.serviceAccountName==$name)] | select(length==1) | .[0].metadata.name' "$work/deployments"
}
lb_deploy=$(deployment_for "$lbc") || die "Comprueba la service account del controlador del ALB."
ca_deploy=$(deployment_for "$ca") || die "Comprueba la service account del autoscaler."
k rollout status "deployment/$lb_deploy" --timeout=2m
k rollout status "deployment/$ca_deploy" --timeout=2m
ca_image=$(k get deployment "$ca_deploy" -o json | jq -er '[.spec.template.spec.containers[].image |
  select(contains("cluster-autoscaler:"))] | first')
[[ "$ca_image" =~ :v?${minor//./\\.}\.[0-9]+(@sha256:[a-f0-9]+)?$ ]] || die "Imagen inesperada: $ca_image"
k get deployments "$lb_deploy" "$ca_deploy" -o wide

echo "Esperando a que el autoscaler incluya su ASG en cluster-autoscaler-status..."
for attempt in {1..36}; do
  if k get configmap cluster-autoscaler-status --ignore-not-found -o jsonpath='{.data.status}' > "$work/status" &&
      grep -Fq -- "$asg" "$work/status"; then
    printf 'ASG_DESCUBIERTO=%s\n' "$asg"
    jq -r '.AutoScalingGroups[0] | "MIN=\(.MinSize)  DESEADO=\(.DesiredCapacity)  MAX=\(.MaxSize)"' "$work/asg"
    echo "IMAGEN_AUTOSCALER=$ca_image"
    echo '[OK] Controladores disponibles y grupo detectado por Cluster Autoscaler.'
    exit 0
  fi
  sleep 5
done
k logs "deployment/$ca_deploy" --tail=45 || :
die "El autoscaler todavía no ha publicado el ASG de la demo. Revisa sus logs y su asociación IAM."
