#!/usr/bin/env bash
# lab-up.sh — Orquestra todo o laboratório DevOps:
#
#   1. Rede Docker "coolify"
#   2. Coolify: inicia stack/proxy (instalação existente em /data/coolify)
#   3. Certificados (ci/makeca.sh)
#   4. GitLab + dnsmasq (ci/docker-compose.yml)
#   5. Setup do GitLab (ci/run-lab-setup.sh): usuário, projeto, runner, PAT
#   6. GitLab Runner (ci/runner-setup.sh)
#   7. Coolify: admin, token, servidor local e aplicação de deploy
#   8. DNS do host (ci/dns-local_registre.sh)
#
# Uso:
#   ./lab-up.sh                              # executa todos os estágios
#   ./lab-up.sh --skip-certs                 # não gera certificados
#   ./lab-up.sh --skip-dns                   # não configura DNS do host
#   ./lab-up.sh --skip-gitlab                # não sobe/configura GitLab
#   ./lab-up.sh --skip-runner                # não cria/atualiza o runner
#   ./lab-up.sh --skip-coolify               # não configura admin/token/app do Coolify
#   ./lab-up.sh --trigger-pipeline           # envia main atual e dispara a pipeline
#   ./lab-up.sh --push                       # envia main atual sem disparar pipeline
#   --push                                   Envia a main local para o remote GitLab
#   --no-push                                Não envia código, mesmo com --trigger-pipeline
#   --uuid UUID                              UUID da aplicação Coolify para o deploy
#   --force                                  Força recriação do admin/token do Coolify
#   -h, --help                               Esta ajuda
#
# Variáveis de ambiente (defaults):
#   COOLIFY_NETWORK=coolify                  Nome da rede Docker
#   GITLAB_CONTAINER=gitlab                  Nome do container GitLab
#   GITLAB_REMOTE=gitlab                     Remote Git de destino do push
#   COOLIFY_CONTAINER=coolify                Nome do container Coolify
#   COOLIFY_SOURCE_DIR=/data/coolify/source  Compose/.env da instalação do Coolify
#   COOLIFY_PROXY_DIR=/data/coolify/proxy    Compose do proxy Traefik do Coolify
#   COOLIFY_WAIT_TIMEOUT=180                 Timeout para o Coolify ficar rodando (s)
#   COOLIFY_SERVER_WAIT_TIMEOUT=120          Timeout da validação SSH do servidor local (s)
#   COMPOSE_FILE=ci/docker-compose.yml       Compose do GitLab/DNS
#   PG_TIMEOUT=600                           Timeout PostgreSQL (s)
#   RAILS_TIMEOUT=300                        Timeout Rails (s)
#   NGINX_TIMEOUT=120                        Timeout nginx (s)
#   COOLIFY_ADMIN_EMAIL=admin@coolify.test   Email do admin Coolify
#   COOLIFY_ADMIN_PASSWORD=                  Senha do admin Coolify (gerada se vazia)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

COOLIFY_NETWORK="${COOLIFY_NETWORK:-coolify}"
GITLAB_CONTAINER="${GITLAB_CONTAINER:-gitlab}"
GITLAB_REMOTE="${GITLAB_REMOTE:-gitlab}"
COOLIFY_CONTAINER="${COOLIFY_CONTAINER:-coolify}"
COOLIFY_SOURCE_DIR="${COOLIFY_SOURCE_DIR:-/data/coolify/source}"
COOLIFY_PROXY_DIR="${COOLIFY_PROXY_DIR:-/data/coolify/proxy}"
COOLIFY_WAIT_TIMEOUT="${COOLIFY_WAIT_TIMEOUT:-180}"
COMPOSE_FILE="${COMPOSE_FILE:-ci/docker-compose.yml}"
PG_TIMEOUT="${PG_TIMEOUT:-600}"
RAILS_TIMEOUT="${RAILS_TIMEOUT:-300}"
NGINX_TIMEOUT="${NGINX_TIMEOUT:-120}"

SKIP_CERTS=0
SKIP_DNS=0
SKIP_GITLAB=0
SKIP_RUNNER=0
SKIP_COOLIFY=0
FORCE=0
TRIGGER_PIPELINE=0
PUSH_MAIN=0
NO_PUSH=0
COOLIFY_RESOURCE_UUID="${COOLIFY_RESOURCE_UUID:-}"
PIPELINE_URL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-certs) SKIP_CERTS=1 ;;
    --skip-dns)   SKIP_DNS=1 ;;
    --skip-gitlab) SKIP_GITLAB=1 ;;
    --skip-runner) SKIP_RUNNER=1 ;;
    --skip-coolify) SKIP_COOLIFY=1 ;;
    --trigger-pipeline|--pipeline) TRIGGER_PIPELINE=1 ;;
    --push)       PUSH_MAIN=1 ;;
    --no-push)    NO_PUSH=1 ;;
    --force)      FORCE=1 ;;
    --uuid)
      [[ $# -ge 2 ]] || die "--uuid exige um valor"
      COOLIFY_RESOURCE_UUID="$2"; shift
      ;;
    --uuid=*) COOLIFY_RESOURCE_UUID="${1#--uuid=}" ;;
    -h|--help)
      sed -n '2,/^set -euo pipefail$/p' "${BASH_SOURCE[0]}" \
        | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "opção desconhecida: $1 (use --help)" >&2; exit 1 ;;
  esac
  shift
done

if [[ "$NO_PUSH" -eq 1 ]]; then
  PUSH_MAIN=0
elif [[ "$TRIGGER_PIPELINE" -eq 1 ]]; then
  PUSH_MAIN=1
fi

log()  { printf '▶ %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# Pré-requisitos
# -----------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker não encontrado"
command -v docker compose >/dev/null 2>&1 || die "docker compose não encontrado"
command -v curl >/dev/null 2>&1 || die "curl não encontrado"

# -----------------------------------------------------------------------------
# 0. Rede Docker "coolify"
# -----------------------------------------------------------------------------
ensure_network() {
  if docker network inspect "$COOLIFY_NETWORK" >/dev/null 2>&1; then
    ok "Rede Docker '${COOLIFY_NETWORK}' já existe."
  else
    log "Criando rede Docker '${COOLIFY_NETWORK}'..."
    docker network create --driver bridge "$COOLIFY_NETWORK" \
      || die "falha ao criar a rede '${COOLIFY_NETWORK}'"
    ok "Rede '${COOLIFY_NETWORK}' criada."
  fi
}

# -----------------------------------------------------------------------------
# 1. Certificados (ci/makeca.sh)
# -----------------------------------------------------------------------------
run_certs() {
  if [[ "$SKIP_CERTS" -eq 1 ]]; then
    warn "Certificados ignorados (--skip-certs)."
    return 0
  fi
  log "Gerando certificados (ci/makeca.sh)..."
  if ! ./ci/makeca.sh; then
    die "falha ao gerar certificados."
  fi
  ok "Certificados gerados."
}

# -----------------------------------------------------------------------------
# 2. GitLab + dnsmasq (ci/docker-compose.yml)
# -----------------------------------------------------------------------------
run_gitlab_stack() {
  if [[ "$SKIP_GITLAB" -eq 1 ]]; then
    warn "GitLab ignorado (--skip-gitlab)."
    return 0
  fi
  log "Subindo GitLab + dnsmasq (${COMPOSE_FILE})..."
  docker compose -f "$COMPOSE_FILE" up -d \
    || die "falha ao subir o stack de GitLab/dnsmasq."
  ok "Stack GitLab/dnsmasq subido."
}

# -----------------------------------------------------------------------------
# 3. Setup do GitLab (ci/run-lab-setup.sh)
# -----------------------------------------------------------------------------
run_gitlab_setup() {
  if [[ "$SKIP_GITLAB" -eq 1 ]]; then
    return 0
  fi
  log "Executando setup do GitLab (usuário, projeto, runner, PAT)..."
  if ! ./ci/run-lab-setup.sh; then
    die "setup do GitLab falhou."
  fi
  ok "GitLab configurado."
}

# -----------------------------------------------------------------------------
# 4. GitLab Runner (ci/runner-setup.sh)
# -----------------------------------------------------------------------------
run_runner() {
  if [[ "$SKIP_RUNNER" -eq 1 ]]; then
    warn "Runner ignorado (--skip-runner)."
    return 0
  fi
  log "Configurando GitLab Runner (ci/runner-setup.sh)..."
  local runner_args=()
  [[ "$FORCE" -eq 1 ]] && runner_args+=(--force)
  if ! ./ci/runner-setup.sh "${runner_args[@]}"; then
    die "falha ao configurar o GitLab Runner."
  fi
  ok "GitLab Runner configurado."
}

# -----------------------------------------------------------------------------
# 5. Coolify: inicia stack/proxy e verifica containers
# -----------------------------------------------------------------------------
start_coolify_stack() {
  # /data/coolify é 700 e pertence ao UID do container; use sudo para testar.
  if ! sudo test -f "${COOLIFY_SOURCE_DIR}/docker-compose.yml"; then
    warn "Compose do Coolify não encontrado em ${COOLIFY_SOURCE_DIR}."
    return 1
  fi

  local compose_files=(-f "${COOLIFY_SOURCE_DIR}/docker-compose.yml")
  if sudo test -f "${COOLIFY_SOURCE_DIR}/docker-compose.prod.yml"; then
    compose_files+=(-f "${COOLIFY_SOURCE_DIR}/docker-compose.prod.yml")
  fi
  local env_args=()
  if sudo test -f "${COOLIFY_SOURCE_DIR}/.env"; then
    env_args+=(--env-file "${COOLIFY_SOURCE_DIR}/.env")
  else
    warn "Arquivo .env do Coolify não encontrado em ${COOLIFY_SOURCE_DIR}."
  fi

  log "Iniciando stack do Coolify (${COOLIFY_SOURCE_DIR})..."
  sudo docker compose --project-directory "${COOLIFY_SOURCE_DIR}" \
    "${compose_files[@]}" "${env_args[@]}" up -d \
    || return 1
  ok "Stack do Coolify iniciado."
}

wait_for_coolify() {
  local deadline=$((SECONDS + COOLIFY_WAIT_TIMEOUT))
  while (( SECONDS < deadline )); do
    if docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true; then
      return 0
    fi
    sleep 2
  done
  return 1
}

ensure_coolify_proxy() {
  local proxy_compose="${COOLIFY_PROXY_DIR}/docker-compose.yml"
  if ! sudo test -f "$proxy_compose"; then
    warn "Compose do proxy não encontrado em ${COOLIFY_PROXY_DIR}."
    return 0
  fi
  if docker inspect -f '{{.State.Running}}' coolify-proxy 2>/dev/null | grep -qx true; then
    ok "Container 'coolify-proxy' já está rodando."
    return 0
  fi
  log "Iniciando proxy do Coolify..."
  if ! sudo docker compose -f "$proxy_compose" up -d; then
    warn "falha ao iniciar o proxy do Coolify."
    return 1
  fi
  ok "Proxy do Coolify iniciado."
}

ensure_coolify_running() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    return 0
  fi

  if docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true; then
    ok "Container '${COOLIFY_CONTAINER}' já está rodando."
  else
    log "Container '${COOLIFY_CONTAINER}' não está rodando. Tentando iniciar o stack do Coolify..."
    local stack_started=0
    if start_coolify_stack; then
      stack_started=1
    else
      # Fallback para instalações antigas que ainda tenham containers parados.
      for c in coolify coolify-db coolify-redis coolify-proxy coolify-sentinel coolify-proxy-error-pages; do
        if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
          docker start "$c" >/dev/null 2>&1 || true
        fi
      done
    fi

    # Se o compose não existe e nenhum container foi iniciado, falhe rápido
    # em vez de aguardar o timeout completo.
    if [[ "$stack_started" -eq 0 ]] \
      && ! docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true; then
      warn "Container '${COOLIFY_CONTAINER}' não existe e o stack não pôde ser iniciado."
      warn "Instale o Coolify em ${COOLIFY_SOURCE_DIR} ou ajuste COOLIFY_SOURCE_DIR."
      return 1
    fi
  fi

  if ! wait_for_coolify; then
    warn "Container '${COOLIFY_CONTAINER}' não ficou rodando após ${COOLIFY_WAIT_TIMEOUT}s."
    warn "Verifique ${COOLIFY_SOURCE_DIR} ou instale o Coolify manualmente."
    return 1
  fi

  ensure_coolify_proxy || return 1
  ok "Serviços do Coolify ativos."
}

# -----------------------------------------------------------------------------
# 6. Coolify Admin (ci/coolify-create-admin.sh)
# -----------------------------------------------------------------------------
run_coolify_admin() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    warn "Coolify ignorado (--skip-coolify)."
    return 0
  fi

  log "Criando/verificando admin do Coolify (ci/coolify-create-admin.sh)..."
  local admin_args=(--email "${COOLIFY_ADMIN_EMAIL:-admin@coolify.test}")
  if [[ -n "${COOLIFY_ADMIN_PASSWORD:-}" ]]; then
    admin_args+=(--password "$COOLIFY_ADMIN_PASSWORD")
  fi
  [[ "$FORCE" -eq 1 ]] && admin_args+=(--force)
  if ! ./ci/coolify-create-admin.sh "${admin_args[@]}"; then
    die "falha ao criar o admin do Coolify."
  fi
  ok "Admin do Coolify pronto."
}

# -----------------------------------------------------------------------------
# 7. Coolify Token (ci/coolify-token.sh --force --uuid ...)
# -----------------------------------------------------------------------------
run_coolify_token() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    return 0
  fi

  local token_args=(--force)
  [[ -n "$COOLIFY_RESOURCE_UUID" ]] && token_args+=(--uuid "$COOLIFY_RESOURCE_UUID")

  log "Criando token do Coolify (ci/coolify-token.sh --force ...)"
  if ! ./ci/coolify-token.sh "${token_args[@]}"; then
    die "falha ao criar o token do Coolify."
  fi
  ok "Token do Coolify criado."
}

# -----------------------------------------------------------------------------
# 7a. Coolify local server SSH (ci/coolify-local-server.sh)
# -----------------------------------------------------------------------------
run_coolify_server() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    return 0
  fi

  log "Garantindo acesso SSH do Coolify ao host local..."
  if ! ./ci/coolify-local-server.sh; then
    die "falha ao configurar o servidor local do Coolify."
  fi
  ok "Servidor local do Coolify acessível."
}

# -----------------------------------------------------------------------------
# 7b. Coolify App (ci/coolify_test.py --ensure --no-deploy)
# -----------------------------------------------------------------------------
run_coolify_app() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    return 0
  fi
  if [[ -n "$COOLIFY_RESOURCE_UUID" ]]; then
    warn "COOLIFY_RESOURCE_UUID informado; pulando criação/atualização da aplicação."
    return 0
  fi

  log "Criando/atualizando aplicação do laboratório no Coolify..."
  if ! python3 ci/coolify_test.py --ensure --no-deploy; then
    die "falha ao criar/atualizar a aplicação no Coolify."
  fi
  ok "Aplicação do Coolify pronta."
}

# -----------------------------------------------------------------------------
# 8. DNS do host (ci/dns-local_registre.sh)
# -----------------------------------------------------------------------------
run_dns() {
  if [[ "$SKIP_DNS" -eq 1 ]]; then
    warn "DNS do host ignorado (--skip-dns)."
    return 0
  fi
  log "Configurando DNS do host (ci/dns-local_registre.sh)..."
  if ! ./ci/dns-local_registre.sh; then
    warn "DNS do host não configurado (sudo pode ser necessário). Continuando."
    return 0
  fi
  ok "DNS do host configurado."
}

# -----------------------------------------------------------------------------
# 9. Push da main local para o GitLab (opcional)
# -----------------------------------------------------------------------------
run_push() {
  if [[ "$PUSH_MAIN" -eq 0 ]]; then
    return 0
  fi

  command -v git >/dev/null 2>&1 || die "git não encontrado"
  git rev-parse --verify refs/heads/main >/dev/null 2>&1 \
    || die "branch local 'main' não existe"

  if [[ -n "$(git status --porcelain)" ]]; then
    warn "há alterações não commitadas; apenas o commit atual da main será enviado."
  fi

  local target="$GITLAB_REMOTE"
  if ! git remote get-url "$target" >/dev/null 2>&1; then
    local secrets_file="ci/secrets/lab-secrets.env"
    [[ -f "$secrets_file" ]] || die "segredos do GitLab não encontrados em $secrets_file"
    set -a
    # shellcheck disable=SC1090
    . "$secrets_file"
    set +a
    target="${PROJECT_SSH_URL:?PROJECT_SSH_URL ausente em $secrets_file}"
  fi

  log "Enviando main local para ${target}/main (sem disparar pipeline)..."
  if ! git push -o ci.skip "$target" main:main; then
    die "falha ao enviar a main para ${target}"
  fi
  ok "main enviada para ${target}/main."
}

# -----------------------------------------------------------------------------
# 10. Pipeline do GitLab (opcional)
# -----------------------------------------------------------------------------
run_pipeline() {
  if [[ "$TRIGGER_PIPELINE" -eq 0 ]]; then
    return 0
  fi

  local secrets_file="ci/secrets/lab-secrets.env"
  [[ -f "$secrets_file" ]] || die "segredos do GitLab não encontrados em $secrets_file"
  set -a
  # shellcheck disable=SC1090
  . "$secrets_file"
  set +a

  : "${GITLAB_URL:?GITLAB_URL ausente em $secrets_file}"
  : "${GITLAB_PAT:?GITLAB_PAT ausente em $secrets_file}"
  : "${GITLAB_PROJECT_ID:?GITLAB_PROJECT_ID ausente em $secrets_file}"

  local base="${GITLAB_URL%/}"
  local resolve_args=()
  # A pipeline é disparada pelo host. Para não depender do systemd-resolved
  # ou de /etc/hosts, resolve o domínio local diretamente para o proxy.
  case "$base" in
    https://gitlab.test*) resolve_args+=(--resolve "gitlab.test:443:127.0.0.1") ;;
    http://gitlab.test*)  resolve_args+=(--resolve "gitlab.test:80:127.0.0.1") ;;
  esac

  log "Verificando acesso à API do GitLab..."
  curl --fail-with-body --silent --show-error \
    --retry 5 --retry-delay 2 --retry-connrefused --max-time 20 \
    "${resolve_args[@]}" \
    --header "PRIVATE-TOKEN: $GITLAB_PAT" \
    --header "Accept: application/json" \
    "${base}/api/v4/projects/${GITLAB_PROJECT_ID}" >/dev/null \
    || die "GitLab inacessível em ${base} para disparar a pipeline."

  local response
  log "Disparando pipeline da branch main no GitLab..."
  # Não reexecutar o POST em caso de falha de transporte: ele não é idempotente
  # e poderia criar duas pipelines. A API já foi verificada acima.
  response="$(curl --fail-with-body --silent --show-error \
    --max-time 30 \
    "${resolve_args[@]}" \
    --request POST \
    --header "PRIVATE-TOKEN: $GITLAB_PAT" \
    --header "Accept: application/json" \
    "${base}/api/v4/projects/${GITLAB_PROJECT_ID}/pipeline?ref=main")" \
    || die "falha ao disparar a pipeline no GitLab."

  local pipeline_info=""
  pipeline_info="$(printf '%s' "$response" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(data.get("id", "?"), data.get("status", "?"), data.get("web_url", ""))
' 2>/dev/null)" || true

  local pipeline_id="?"
  local pipeline_status="created"
  PIPELINE_URL=""
  if [[ -n "$pipeline_info" ]]; then
    read -r pipeline_id pipeline_status PIPELINE_URL <<< "$pipeline_info"
  fi

  ok "Pipeline disparada: id=${pipeline_id:-?} status=${pipeline_status:-?}"
  if [[ -n "$PIPELINE_URL" ]]; then
    printf '   %s\n' "$PIPELINE_URL"
  else
    printf '   Resposta do GitLab: %s\n' "$response"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Resumo
# -----------------------------------------------------------------------------
print_summary() {
  printf '\n'
  ok "Laboratório concluído."
  printf '\n'
  printf 'Estágios executados:\n'
  [[ "$SKIP_COOLIFY" -eq 0 ]] && printf '  - Coolify stack/proxy: OK\n'
  [[ "$SKIP_CERTS" -eq 0 ]] && printf '  - certificados: OK\n'
  [[ "$SKIP_GITLAB" -eq 0 ]] && printf '  - GitLab + dnsmasq: OK\n'
  [[ "$SKIP_GITLAB" -eq 0 ]] && printf '  - setup do GitLab: OK\n'
  [[ "$SKIP_RUNNER" -eq 0 ]] && printf '  - GitLab Runner: OK\n'
  [[ "$SKIP_COOLIFY" -eq 0 ]] && printf '  - Coolify admin + token + servidor + app: OK\n'
  [[ "$SKIP_DNS" -eq 0 ]] && printf '  - DNS do host: OK\n'
  [[ "$PUSH_MAIN" -eq 1 ]] && printf '  - push main -> GitLab: OK\n'
  printf '\n'
  printf 'Arquivos de segredos (não versionados):\n'
  printf '  - ci/secrets/lab-secrets.env\n'
  printf '  - ci/secrets/coolify.env\n'
  printf '  - ci/secrets/coolify-admin.env\n'
  printf '\n'
  printf 'Próximos passos sugeridos:\n'
  printf '  1. Verificar o runner no GitLab: %s/-/runners\n' "${GITLAB_URL:-https://gitlab.test}"
  printf '  2. Verificar o Coolify: http://127.0.0.1:8000\n'
  if [[ -n "$PIPELINE_URL" ]]; then
    printf '  3. Pipeline disparada: %s\n' "$PIPELINE_URL"
  else
    printf '  3. Rodar o pipeline de deploy no GitLab CI\n'
  fi
  printf '\n'
}

# -----------------------------------------------------------------------------
# Execução
# -----------------------------------------------------------------------------
main() {
  ensure_network
  ensure_coolify_running
  run_certs
  run_gitlab_stack
  run_gitlab_setup
  run_runner
  run_coolify_admin
  run_coolify_token
  run_coolify_server
  run_coolify_app
  run_dns
  run_push
  run_pipeline
  print_summary
}

main "$@"
