#!/usr/bin/env bash
# Cria/atualiza o container gitlab-runner com executor Docker.
#
# O token do runner é gerado por ci/run-lab-setup.sh e fica em
# ci/secrets/lab-secrets.env. Este script usa esse token para registrar o
# runner e sobe o container com:
#   - socket do Docker do host;
#   - builds dir no MESMO caminho no host e no container;
#   - rede Docker "coolify";
#   - CA local do laboratório.
#
# O registro usa GITLAB_INTERNAL_URL (ex.: http://gitlab) quando ela existe,
# pois o registro acontece em um container na rede "coolify". O host continua
# usando GITLAB_URL (ex.: https://gitlab.test).
#
# Uso:
#   ./ci/runner-setup.sh [opções]
#
# Opções:
#   --env ARQUIVO           Arquivo com GITLAB_URL/GITLAB_INTERNAL_URL/
#                           GITLAB_RUNNER_TOKEN
#                           (padrão: ci/secrets/lab-secrets.env)
#   --force                 Remove e recria o container e o config.toml
#   --runner-home DIR       Diretório de config/builds (padrão: ci/gitlab-runner)
#   --builds-dir DIR        Diretório de builds (padrão: <runner-home>/builds)
#   --network NOME          Rede Docker dos jobs (padrão: coolify)
#   --image IMAGEM          Imagem do runner (padrão: gitlab/gitlab-runner:latest)
#   --docker-image IMAGEM   Imagem padrão dos jobs (padrão: alpine:latest)
#   -h, --help              Esta ajuda
#
# Exemplos:
#   ./ci/runner-setup.sh
#   ./ci/runner-setup.sh --force
#   RUNNER_BUILDS="$HOME/gitlab-runner/builds" ./ci/runner-setup.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULT_ENV_FILE="${SCRIPT_DIR}/secrets/lab-secrets.env"
ENV_FILE=""
LOAD_ENV=1
FORCE=0

RUNNER_CONTAINER="${RUNNER_CONTAINER:-gitlab-runner}"
RUNNER_IMAGE="${RUNNER_IMAGE:-gitlab/gitlab-runner:latest}"
RUNNER_HOME="${RUNNER_HOME:-${SCRIPT_DIR}/gitlab-runner}"
RUNNER_BUILDS="${RUNNER_BUILDS:-}"
RUNNER_NETWORK="${RUNNER_NETWORK:-coolify}"
RUNNER_DOCKER_IMAGE="${RUNNER_DOCKER_IMAGE:-alpine:latest}"
RUNNER_CA="${RUNNER_CA:-${SCRIPT_DIR}/ca/rootCA.pem}"

log()  { printf '▶ %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Cria/atualiza o container gitlab-runner com executor Docker.

Uso:
  ./ci/runner-setup.sh [opções]

Opções:
  --env ARQUIVO           Arquivo com GITLAB_URL/GITLAB_INTERNAL_URL/
                          GITLAB_RUNNER_TOKEN
                          (padrão: ci/secrets/lab-secrets.env)
  --force                 Remove e recria o container e o config.toml
  --runner-home DIR       Diretório de config/builds (padrão: ci/gitlab-runner)
  --builds-dir DIR        Diretório de builds (padrão: <runner-home>/builds)
  --network NOME          Rede Docker dos jobs (padrão: coolify)
  --image IMAGEM          Imagem do runner (padrão: gitlab/gitlab-runner:latest)
  --docker-image IMAGEM   Imagem padrão dos jobs (padrão: alpine:latest)
  -h, --help              Esta ajuda

Pré-requisito: rodar ./ci/run-lab-setup.sh antes, para gerar
ci/secrets/lab-secrets.env com GITLAB_URL, GITLAB_INTERNAL_URL e
GITLAB_RUNNER_TOKEN.
EOF
}

# ---------------------------------------------------------------------------
# Carrega o .env antes de aplicar os argumentos.
# ---------------------------------------------------------------------------
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
  esac
done

ARGS=("$@")
for ((i = 0; i < ${#ARGS[@]}; i++)); do
  case "${ARGS[$i]}" in
    --env) ENV_FILE="${ARGS[$((i + 1))]:-}" ;;
    --env=*) ENV_FILE="${ARGS[$i]#--env=}" ;;
  esac
done
ENV_FILE="${ENV_FILE:-$DEFAULT_ENV_FILE}"

load_env() {
  local file="$1"
  [[ -f "$file" ]] || die "arquivo de segredos não encontrado: $file (rode ./ci/run-lab-setup.sh)"
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
}

if [[ "$LOAD_ENV" -eq 1 ]]; then
  load_env "$ENV_FILE"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)
      [[ $# -ge 2 ]] || die "--env exige um caminho"
      ENV_FILE="$2"; shift
      ;;
    --env=*) ENV_FILE="${1#--env=}" ;;
    --force) FORCE=1 ;;
    --runner-home)
      [[ $# -ge 2 ]] || die "--runner-home exige um caminho"
      RUNNER_HOME="$2"; shift
      ;;
    --runner-home=*) RUNNER_HOME="${1#--runner-home=}" ;;
    --builds-dir)
      [[ $# -ge 2 ]] || die "--builds-dir exige um caminho"
      RUNNER_BUILDS="$2"; shift
      ;;
    --builds-dir=*) RUNNER_BUILDS="${1#--builds-dir=}" ;;
    --network)
      [[ $# -ge 2 ]] || die "--network exige um valor"
      RUNNER_NETWORK="$2"; shift
      ;;
    --network=*) RUNNER_NETWORK="${1#--network=}" ;;
    --image)
      [[ $# -ge 2 ]] || die "--image exige um valor"
      RUNNER_IMAGE="$2"; shift
      ;;
    --image=*) RUNNER_IMAGE="${1#--image=}" ;;
    --docker-image)
      [[ $# -ge 2 ]] || die "--docker-image exige um valor"
      RUNNER_DOCKER_IMAGE="$2"; shift
      ;;
    --docker-image=*) RUNNER_DOCKER_IMAGE="${1#--docker-image=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Pré-requisitos e caminhos absolutos.
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker não encontrado"
docker network inspect "$RUNNER_NETWORK" >/dev/null 2>&1 \
  || die "rede Docker '$RUNNER_NETWORK' não existe"

: "${GITLAB_URL:?GITLAB_URL ausente em $ENV_FILE}"
: "${GITLAB_RUNNER_TOKEN:?GITLAB_RUNNER_TOKEN ausente em $ENV_FILE (rode ./ci/run-lab-setup.sh)}"

# O container de registro e o runner rodam na rede "coolify". Preferimos o
# nome do container (GITLAB_INTERNAL_URL); GITLAB_URL fica para uso no host.
RUNNER_GITLAB_URL="${GITLAB_INTERNAL_URL:-$GITLAB_URL}"
# O GitLab envia a URL de clone baseada no external_url (ex.: https://gitlab.test).
# Dentro da rede Docker usamos a URL interna para evitar DNS/TLS do host.
RUNNER_CLONE_URL="${RUNNER_CLONE_URL:-$RUNNER_GITLAB_URL}"
case "$GITLAB_RUNNER_TOKEN" in
  '<'*) die "GITLAB_RUNNER_TOKEN é um placeholder; rode ./ci/run-lab-setup.sh --force" ;;
esac

[[ -f "$RUNNER_CA" ]] || die "CA não encontrado em $RUNNER_CA"

mkdir -p "$RUNNER_HOME"
RUNNER_HOME="$(realpath -m "$RUNNER_HOME")"
RUNNER_BUILDS="$(realpath -m "${RUNNER_BUILDS:-${RUNNER_HOME}/builds}")"
RUNNER_CONFIG_DIR="${RUNNER_HOME}/config"
mkdir -p "$RUNNER_CONFIG_DIR" "$RUNNER_BUILDS"

# O runner precisa escrever no builds dir; o container roda como root.
umask 077
chmod 755 "$RUNNER_BUILDS"
chmod 700 "$RUNNER_CONFIG_DIR"

RUNNER_DESCRIPTION="${GITLAB_RUNNER_DESCRIPTION:-automation-runner}"
RUNNER_TAGS="${GITLAB_RUNNER_TAGS:-local,docker}"

# ---------------------------------------------------------------------------
# Container existente: reutiliza, a menos que --force.
# ---------------------------------------------------------------------------
container_exists=0
if docker inspect "$RUNNER_CONTAINER" >/dev/null 2>&1; then
  container_exists=1
fi

if [[ "$FORCE" -eq 1 ]]; then
  log "Removendo container '$RUNNER_CONTAINER' e config antigo (--force)..."
  if [[ "$container_exists" -eq 1 ]]; then
    docker rm -f "$RUNNER_CONTAINER" >/dev/null
  fi
  rm -f "${RUNNER_CONFIG_DIR}/config.toml"
  container_exists=0
fi

# ---------------------------------------------------------------------------
# Registro: só quando ainda não existe config.toml.
# ---------------------------------------------------------------------------
CONFIG_FILE="${RUNNER_CONFIG_DIR}/config.toml"
registered=0

if [[ ! -s "$CONFIG_FILE" ]]; then
  log "Registrando runner '$RUNNER_DESCRIPTION' em $RUNNER_GITLAB_URL..."
  register_tls_args=()
  if [[ "$RUNNER_GITLAB_URL" == https://* ]]; then
    register_tls_args+=(
      -v "${RUNNER_CA}:/etc/gitlab-runner/certs/ca.crt:ro"
      --tls-ca-file /etc/gitlab-runner/certs/ca.crt
    )
  fi
  docker run --rm \
    --network "$RUNNER_NETWORK" \
    -v "${RUNNER_CONFIG_DIR}:/etc/gitlab-runner" \
    "${register_tls_args[@]}" \
    "$RUNNER_IMAGE" register \
      --non-interactive \
      --url "$RUNNER_GITLAB_URL" \
      --clone-url "$RUNNER_CLONE_URL" \
      --token "$GITLAB_RUNNER_TOKEN" \
      --executor docker \
      --docker-image "$RUNNER_DOCKER_IMAGE" \
      --description "$RUNNER_DESCRIPTION" \
      --tag-list "$RUNNER_TAGS" \
      --builds-dir "$RUNNER_BUILDS" \
      --docker-volumes /var/run/docker.sock:/var/run/docker.sock \
      --docker-volumes "${RUNNER_BUILDS}:${RUNNER_BUILDS}" \
      --docker-network-mode "$RUNNER_NETWORK"
  ok "Runner registrado em $CONFIG_FILE"
  registered=1
else
  log "Config existente em $CONFIG_FILE — reutilizando."
fi

# ---------------------------------------------------------------------------
# Container do runner.
# ---------------------------------------------------------------------------
if [[ "$container_exists" -eq 0 ]]; then
  log "Criando container '$RUNNER_CONTAINER'..."
  docker run -d \
    --name "$RUNNER_CONTAINER" \
    --restart always \
    --network "$RUNNER_NETWORK" \
    --hostname gitlab-runner.test \
    -v "${RUNNER_CONFIG_DIR}:/etc/gitlab-runner" \
    -v "${RUNNER_BUILDS}:${RUNNER_BUILDS}" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${RUNNER_CA}:/etc/gitlab-runner/certs/ca.crt:ro" \
    "$RUNNER_IMAGE" >/dev/null
  ok "Container criado."
else
  if [[ "$registered" -eq 1 ]]; then
    log "Container '$RUNNER_CONTAINER' já existe; reiniciando com o novo config..."
    docker restart "$RUNNER_CONTAINER" >/dev/null
  else
    log "Container '$RUNNER_CONTAINER' já existe; garantindo que está rodando..."
    docker start "$RUNNER_CONTAINER" >/dev/null
  fi
fi

# ---------------------------------------------------------------------------
# Verificação básica.
# ---------------------------------------------------------------------------
sleep 2
docker inspect -f '{{.State.Running}}' "$RUNNER_CONTAINER" 2>/dev/null | grep -qx true \
  || die "container '$RUNNER_CONTAINER' não está rodando"

log "Runner configurado:"
docker exec "$RUNNER_CONTAINER" gitlab-runner list 2>&1 || true

if docker exec "$RUNNER_CONTAINER" gitlab-runner verify >/tmp/gitlab-runner-verify.log 2>&1; then
  ok "Runner verificou a conexão com $RUNNER_GITLAB_URL."
else
  warn "não foi possível validar a conexão agora; veja /tmp/gitlab-runner-verify.log"
  sed -n '1,20p' /tmp/gitlab-runner-verify.log >&2 || true
fi

printf '\n'
ok "Container '$RUNNER_CONTAINER' ativo."
printf '   Config: %s\n' "$CONFIG_FILE"
printf '   Builds: %s (mesmo caminho no host e nos jobs)\n' "$RUNNER_BUILDS"
printf '   Executor: docker | Network: %s | Tags: %s\n' "$RUNNER_NETWORK" "$RUNNER_TAGS"
printf '   Logs: docker logs -f %s\n' "$RUNNER_CONTAINER"
