#!/usr/bin/env bash
# lab-up.sh — Orquestra todo o laboratório DevOps:
#
#   1. Certificados (ci/makeca.sh)
#   2. Rede Docker "coolify"
#   3. GitLab + dnsmasq (ci/docker-compose.yml)
#   4. Setup do GitLab (ci/run-lab-setup.sh): usuário, projeto, runner, PAT
#   5. GitLab Runner (ci/runner-setup.sh)
#   6. Coolify: verifica/inicia containers, cria admin e token de deploy
#   7. DNS do host (ci/dns-local_registre.sh)
#
# Uso:
#   ./lab-up.sh                              # executa todos os estágios
#   ./lab-up.sh --skip-certs                 # não gera certificados
#   ./lab-up.sh --skip-dns                   # não configura DNS do host
#   ./lab-up.sh --skip-gitlab                # não sobe/configura GitLab
#   ./lab-up.sh --skip-runner                # não cria/atualiza o runner
#   ./lab-up.sh --skip-coolify               # não configura admin/token do Coolify
#   --uuid UUID                              UUID da aplicação Coolify para o deploy
#   --force                                  Força recriação do token do Coolify
#   -h, --help                               Esta ajuda
#
# Variáveis de ambiente (defaults):
#   COOLIFY_NETWORK=coolify                  Nome da rede Docker
#   GITLAB_CONTAINER=gitlab                  Nome do container GitLab
#   COOLIFY_CONTAINER=coolify                Nome do container Coolify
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
COOLIFY_CONTAINER="${COOLIFY_CONTAINER:-coolify}"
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
COOLIFY_RESOURCE_UUID="${COOLIFY_RESOURCE_UUID:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-certs) SKIP_CERTS=1 ;;
    --skip-dns)   SKIP_DNS=1 ;;
    --skip-gitlab) SKIP_GITLAB=1 ;;
    --skip-runner) SKIP_RUNNER=1 ;;
    --skip-coolify) SKIP_COOLIFY=1 ;;
    --force)      FORCE=1 ;;
    --uuid)
      [[ $# -ge 2 ]] || die "--uuid exige um valor"
      COOLIFY_RESOURCE_UUID="$2"; shift
      ;;
    --uuid=*) COOLIFY_RESOURCE_UUID="${1#--uuid=}" ;;
    -h|--help)
      sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "opção desconhecida: $1 (use --help)" >&2; exit 1 ;;
  esac
  shift
done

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
# 5. Coolify: verifica/inicia containers
# -----------------------------------------------------------------------------
ensure_coolify_running() {
  if [[ "$SKIP_COOLIFY" -eq 1 ]]; then
    return 0
  fi

  if docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true; then
    ok "Container '${COOLIFY_CONTAINER}' já está rodando."
    return 0
  fi

  log "Container '${COOLIFY_CONTAINER}' não está rodando. Tentando iniciar serviços do Coolify..."
  # Tenta iniciar containers conhecidos do Coolify, se existirem parados.
  for c in coolify coolify-db coolify-redis coolify-proxy coolify-sentinel coolify-proxy-error-pages; do
    if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
      docker start "$c" >/dev/null 2>&1 || true
    fi
  done

  if ! docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true; then
    warn "Não foi possível iniciar '${COOLIFY_CONTAINER}' automaticamente."
    warn "Instale o Coolify manualmente (ex.: https://coolify.io/docs) e rode este script novamente."
    return 1
  fi

  ok "Serviços do Coolify iniciados."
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
# Resumo
# -----------------------------------------------------------------------------
print_summary() {
  printf '\n'
  ok "Laboratório concluído."
  printf '\n'
  printf 'Estágios executados:\n'
  [[ "$SKIP_CERTS" -eq 0 ]] && printf '  - certificados: OK\n'
  [[ "$SKIP_GITLAB" -eq 0 ]] && printf '  - GitLab + dnsmasq: OK\n'
  [[ "$SKIP_GITLAB" -eq 0 ]] && printf '  - setup do GitLab: OK\n'
  [[ "$SKIP_RUNNER" -eq 0 ]] && printf '  - GitLab Runner: OK\n'
  [[ "$SKIP_COOLIFY" -eq 0 ]] && printf '  - Coolify admin + token: OK\n'
  [[ "$SKIP_DNS" -eq 0 ]] && printf '  - DNS do host: OK\n'
  printf '\n'
  printf 'Arquivos de segredos (não versionados):\n'
  printf '  - ci/secrets/lab-secrets.env\n'
  printf '  - ci/secrets/coolify.env\n'
  printf '  - ci/secrets/coolify-admin.env\n'
  printf '\n'
  printf 'Próximos passos sugeridos:\n'
  printf '  1. Verificar o runner no GitLab: %s/-/runners\n' "${GITLAB_URL:-https://gitlab.test}"
  printf '  2. Verificar o Coolify: http://127.0.0.1:8000\n'
  printf '  3. Rodar o pipeline de deploy no GitLab CI\n'
  printf '\n'
}

# -----------------------------------------------------------------------------
# Execução
# -----------------------------------------------------------------------------
main() {
  ensure_network
  run_certs
  run_gitlab_stack
  run_gitlab_setup
  run_runner
  ensure_coolify_running
  run_coolify_admin
  run_coolify_token
  run_dns
  print_summary
}

main "$@"
