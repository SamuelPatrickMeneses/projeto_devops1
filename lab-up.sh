#!/usr/bin/env bash
# lab-gitlab.sh — Sobe o GitLab e espera ele estar REALMENTE pronto
# antes de rodar o setup (lab-setup.rb via run-lab-setup.sh).
#
# O run-lab-setup.sh antigo esperava o arquivo gitlab-rails-rc, que
# existe ANTES do PostgreSQL aceitar conexões — daí o erro
# "connection to server on socket /var/opt/gitlab/postgresql/.s.PGSQL.5432
#  failed: Connection refused".
#
# Este script espera na ordem correta:
#   1. Container rodando
#   2. Socket do PostgreSQL interno
#   3. Rails respondendo (gitlab-rails runner 'puts :ok')
#   4. nginx aceitando conexão em :80 (informativo)
# Só então chama ./ci/run-lab-setup.sh.
#
# Uso:
#   ./lab-gitlab.sh              # sobe, espera e roda setup
#   ./lab-gitlab.sh --wait-only  # só espera (não roda setup)
#   ./lab-gitlab.sh --skip-wait  # só roda setup (assume já pronto)
#   ./lab-gitlab.sh --no-start   # não recria container, só espera/setup
#
# Variáveis de ambiente (defaults):
#   PG_TIMEOUT=600      # 10 min
#   RAILS_TIMEOUT=300   # 5 min
#   NGINX_TIMEOUT=120   # 2 min
#   GITLAB_CONTAINER=gitlab
#   COMPOSE_FILE=ci/docker-compose.yml
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

GITLAB_CONTAINER="${GITLAB_CONTAINER:-gitlab}"
COMPOSE_FILE="${COMPOSE_FILE:-ci/docker-compose.yml}"
PG_SOCKET="/var/opt/gitlab/postgresql/.s.PGSQL.5432"
PG_TIMEOUT="${PG_TIMEOUT:-600}"
RAILS_TIMEOUT="${RAILS_TIMEOUT:-300}"
NGINX_TIMEOUT="${NGINX_TIMEOUT:-120}"

WAIT_ONLY=0
SKIP_WAIT=0
NO_START=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wait-only) WAIT_ONLY=1 ;;
    --skip-wait) SKIP_WAIT=1 ;;
    --no-start)  NO_START=1 ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
# Helpers
# -----------------------------------------------------------------------------

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$GITLAB_CONTAINER" 2>/dev/null || echo false)" == "true" ]]
}

pg_socket_ready() {
  docker exec "$GITLAB_CONTAINER" test -S "$PG_SOCKET" 2>/dev/null
}

rails_ready() {
  docker exec "$GITLAB_CONTAINER" gitlab-rails runner 'puts :ok' 2>/dev/null \
    | grep -qx 'ok'
}

nginx_ready() {
  docker exec "$GITLAB_CONTAINER" bash -c 'exec 3<>/dev/tcp/127.0.0.1/80' 2>/dev/null
}

wait_for() {
  local label="$1" timeout_s="$2" fn="$3"
  log "Aguardando ${label} (timeout ${timeout_s}s)..."
  local elapsed=0
  while (( elapsed < timeout_s )); do
    if $fn; then
      echo ""
      ok "${label} pronto."
      return 0
    fi
    sleep 3
    elapsed=$((elapsed + 3))
    printf '.'
  done
  echo ""
  return 1
}

dump_logs() {
  warn "Últimas linhas de $1:"
  docker exec "$GITLAB_CONTAINER" tail -50 "$1" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# 1. Garantir que o container está rodando
# -----------------------------------------------------------------------------
if ! docker ps -a --format '{{.Names}}' | grep -qx "$GITLAB_CONTAINER"; then
  log "Container '${GITLAB_CONTAINER}' não existe; criando via compose..."
  docker compose -f "$COMPOSE_FILE" up -d gitlab
elif ! container_running; then
  if [[ "$NO_START" -eq 1 ]]; then
    die "'${GITLAB_CONTAINER}' existe mas não está rodando (use sem --no-start)."
  fi
  log "Container existe mas está parado; subindo..."
  docker compose -f "$COMPOSE_FILE" up -d gitlab
else
  ok "Container '${GITLAB_CONTAINER}' já está rodando."
fi

# -----------------------------------------------------------------------------
# 2. Esperas na ORDEM CORRETA
# -----------------------------------------------------------------------------
if [[ "$SKIP_WAIT" -eq 0 ]]; then
  if ! wait_for "PostgreSQL" "$PG_TIMEOUT" pg_socket_ready; then
    dump_logs "/var/log/gitlab/postgresql/current"
    warn "Dicas:"
    warn "  - df -h /var/lib/docker  (espaço em disco)"
    warn "  - docker exec $GITLAB_CONTAINER gitlab-ctl status"
    warn "  - Se o GitLab já passou de 10min sem subir, veja se 'shm_size' é >= 256m"
    die "PostgreSQL não subiu. Abortando."
  fi

  if ! wait_for "Rails" "$RAILS_TIMEOUT" rails_ready; then
    dump_logs "/var/log/gitlab/gitlab-rails/production.log"
    die "Rails não respondeu. Abortando."
  fi

  if ! wait_for "nginx" "$NGINX_TIMEOUT" nginx_ready; then
    warn "nginx ainda não aceitou conexão em :80; continuando mesmo assim."
  fi
fi

# -----------------------------------------------------------------------------
# 3. Setup (a menos que --wait-only)
# -----------------------------------------------------------------------------
if [[ "$WAIT_ONLY" -eq 1 ]]; then
  ok "Modo --wait-only: setup não será executado."
  exit 0
fi

if [[ ! -x "./ci/run-lab-setup.sh" ]]; then
  die "./ci/run-lab-setup.sh não encontrado ou sem permissão de execução."
fi

log "Executando setup do GitLab..."
if ! ./ci/run-lab-setup.sh; then
  warn "Setup falhou. Diagnóstico:"
  docker exec "$GITLAB_CONTAINER" gitlab-ctl status || true
  exit 1
fi

ok "GitLab configurado com sucesso."

# Resumo rápido
docker exec "$GITLAB_CONTAINER" gitlab-ctl status | head -20
