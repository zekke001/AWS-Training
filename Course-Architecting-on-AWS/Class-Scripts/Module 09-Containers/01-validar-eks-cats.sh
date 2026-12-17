#!/usr/bin/env bash
# Paso 1 de la demo EKS. Ejecutar con Bash en AWS CloudShell.
# Ejemplo: TAG=v1 APP_PORT=8080 HEALTH_PATH=/health bash 01-validar-eks-cats.sh
set -u -o pipefail
export AWS_PAGER=""
REGION=${REGION:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}
REPO=zeke101/containerofcats
TAG=${TAG:-latest}
HEALTH_PATH=${HEALTH_PATH:-/}
APP_PORT=${APP_PORT:-}
IMAGE="$REPO:$TAG"
failed=0
container=""
workdir=$(mktemp -d) || exit 1
cleanup() {
  if [[ -n "$container" ]]; then docker rm -f "$container" >/dev/null || echo "Revisa el contenedor temporal $container" >&2; fi
  rm -rf -- "$workdir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
pending() { printf '[PENDIENTE] %s\n' "$*"; failed=1; }

echo "=== Entorno AWS ==="
echo "REGION=$REGION"
if command -v aws >/dev/null; then
  aws --version
  aws --region "$REGION" sts get-caller-identity --query '{Cuenta:Account,Identidad:Arn}' --output table ||
    pending "Revisa la sesión AWS."
  aws --region "$REGION" eks describe-cluster-versions --default-only --version-status STANDARD_SUPPORT \
    --query 'clusterVersions[].{Version:clusterVersion,Soporte:versionStatus}' --output table ||
    pending "Verifica AWS CLI v2 y el permiso eks:DescribeClusterVersions."
  # DryRunOperation indica que EC2 ha autorizado la solicitud de prueba.
  vpc_check=$(aws --region "$REGION" ec2 create-vpc --cidr-block 10.42.0.0/16 --dry-run 2>&1)
  if [[ "$vpc_check" == *"(DryRunOperation)"* ]]; then
    echo "[OK] EC2 autoriza CreateVpc en la prueba dry-run."
  else
    printf '%s\n' "$vpc_check" >&2
    pending "Revisa ec2:CreateVpc o las condiciones de la cuenta para la VPC de la demo."
  fi
  zones=$(aws --region "$REGION" ec2 describe-instance-type-offerings --location-type availability-zone \
    --filters Name=instance-type,Values=t3.medium --query 'InstanceTypeOfferings[].Location' --output text) &&
    echo "AZ con oferta t3.medium: $zones"
  if [[ $(wc -w <<< "$zones") -lt 2 ]]; then pending "Revisa el acceso a EC2 y la oferta de t3.medium en dos AZ."; fi
else
  pending "Falta AWS CLI."
fi
for tool in kubectl helm; do
  if command -v "$tool" >/dev/null; then
    if [[ "$tool" == kubectl ]]; then kubectl version --client; else helm version --short; fi
  else
    echo "[INFO] $tool pendiente para la fase de despliegue."
  fi
done

echo "=== Imagen $IMAGE ==="
for tool in docker curl; do
  if ! command -v "$tool" >/dev/null; then echo "[PENDIENTE] Falta $tool."; exit 1; fi
done
if ! docker info >/dev/null; then echo "[PENDIENTE] El motor Docker debe estar disponible."; exit 1; fi
if [[ "$HEALTH_PATH" != /* ]]; then echo "HEALTH_PATH debe comenzar por /"; exit 2; fi
if [[ -n "$APP_PORT" ]] && ! [[ "$APP_PORT" =~ ^[1-9][0-9]{0,4}$ && "$APP_PORT" -le 65535 ]]; then
  echo "APP_PORT debe ser un puerto TCP entre 1 y 65535."; exit 2
fi
# Configuración Docker vacía para probar el mismo acceso anónimo que usarían los nodos.
mkdir -p "$workdir/docker"
pull=(docker --config "$workdir/docker" pull)
if [[ "${DOCKER_AUTH:-0}" == 1 ]]; then pull=(docker pull); fi
if ! "${pull[@]}" --platform linux/amd64 "$IMAGE"; then
  echo "[PENDIENTE] Comprueba el tag, la plataforma, el acceso a Docker Hub o un límite de descargas."
  echo "Tags que publica la API de Docker Hub (primera página):"
  curl -fsS --max-time 10 "https://hub.docker.com/v2/namespaces/zeke101/repositories/containerofcats/tags?page_size=100" |
    python3 -c 'import json,sys; print(", ".join(t["name"] for t in json.load(sys.stdin)["results"]))' 2>/dev/null || true
  echo "Si requiere acceso privado, usa docker login en tu terminal y repite con DOCKER_AUTH=1."
  exit 1
fi
arch=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$IMAGE") || exit 1
echo "IMAGEN=$IMAGE"
echo "PLATAFORMA=$arch"
if [[ "$arch" != linux/amd64 ]]; then echo "[PENDIENTE] Los nodos t3.medium requieren linux/amd64."; exit 1; fi
docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE"
if [[ "${DOCKER_AUTH:-0}" == 1 ]]; then echo "PULL=con la configuración Docker del usuario"; else echo "PULL=anónimo"; fi

# EXPOSE puede estar vacío o contener varios puertos. El criterio final es un GET real.
if [[ -n "$APP_PORT" ]]; then
  ports=("$APP_PORT")
else
  mapfile -t ports < <(docker image inspect --format '{{range $p, $_ := .Config.ExposedPorts}}{{println $p}}{{end}}' "$IMAGE" | sed -n 's|/tcp$||p')
  if (( ${#ports[@]} == 0 )); then ports=(80 8080 3000 5000); echo "Sin EXPOSE TCP. Probando ${ports[*]}."; fi
fi
publish=()
for port in "${ports[@]}"; do publish+=(-p "127.0.0.1::${port}/tcp"); done
container=$(docker create --platform linux/amd64 "${publish[@]}" "$IMAGE") || exit 1
docker start "$container" >/dev/null || exit 1
declare -A endpoints
for port in "${ports[@]}"; do endpoints[$port]=$(docker port "$container" "$port/tcp") || exit 1; done
healthy=0
for attempt in {1..20}; do
  if [[ "$(docker inspect --format '{{.State.Running}}' "$container")" != true ]]; then break; fi
  for port in "${ports[@]}"; do
    code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 2 "http://${endpoints[$port]}${HEALTH_PATH}") || continue
    if [[ "$code" == 200 ]]; then
      printf 'PUERTO=%s\nRUTA=%s\nHTTP=%s\n' "$port" "$HEALTH_PATH" "$code"
      healthy=1
      break 2
    fi
  done
  sleep 1
done
if (( healthy == 0 )); then
  docker inspect --format 'Estado={{.State.Status}} ExitCode={{.State.ExitCode}}' "$container"
  pending "Sin HTTP 200 para $HEALTH_PATH en ${ports[*]}. Revisa la ruta, el puerto o la configuración que necesita la app."
fi
if (( failed )); then exit 1; fi
echo "[OK] Consultas AWS, imagen y respuesta HTTP verificadas."
