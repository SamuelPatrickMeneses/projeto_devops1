#!/usr/bin/env bash
# Roda o lab-setup.rb dentro do container GitLab e extrai o .env gerado.
#
# Uso:
#   ./run-lab-setup.sh [diretório-de-saída] [--force]
#
# Exemplos:
#   ./run-lab-setup.sh
#   ./run-lab-setup.sh ./secrets --force
#   LAB_RUNNER_TAGS=shell,docker ./run-lab-setup.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTAINER="${LAB_CONTAINER:-gitlab}"
LOCAL_SCRIPT="${SCRIPT_DIR}/lab-setup.rb"
REMOTE_SCRIPT="/tmp/lab-setup.rb"
REMOTE_SSH_KEY="/tmp/lab-ssh-key.pub"

OUTPUT_DIR="${SCRIPT_DIR}/secrets"
FORCE=0

for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE=1 ;;
    -h|--help)
      sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      OUTPUT_DIR="$arg"
      ;;
  esac
done

[[ -f "$LOCAL_SCRIPT" ]] || { echo "ERROR: $LOCAL_SCRIPT não encontrado" >&2; exit 1; }
command -v docker >/dev/null || { echo 'ERROR: docker não encontrado' >&2; exit 1; }
docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -qx true \
  || { echo "ERROR: container '$CONTAINER' não está rodando" >&2; exit 1; }

# O container pode estar "Up" antes de o Rails estar pronto. O arquivo
# gitlab-rails-rc só é criado depois do primeiro reconfigure; sem ele,
# `gitlab-rails runner` falha.
GITLAB_READY_TIMEOUT="${GITLAB_READY_TIMEOUT:-300}"
wait_for_gitlab_rails() {
  local deadline=$((SECONDS + GITLAB_READY_TIMEOUT))
  local announced=0
  while (( SECONDS < deadline )); do
    if docker exec "$CONTAINER" test -f /opt/gitlab/etc/gitlab-rails-rc >/dev/null 2>&1; then
      return 0
    fi
    if (( announced == 0 )); then
      echo "▶ Aguardando o GitLab inicializar (gitlab-rails-rc)..."
      announced=1
    fi
    sleep 5
  done
  return 1
}

if ! wait_for_gitlab_rails; then
  echo "ERROR: GitLab não ficou pronto em ${GITLAB_READY_TIMEOUT}s." >&2
  echo "       Verifique: docker logs --tail 100 $CONTAINER" >&2
  exit 1
fi

# Arquivo remoto efetivo (permite sobrescrever via LAB_OUTPUT_FILE).
# /tmp é gravável pelo usuário que executa o `gitlab-rails runner`; /etc/gitlab
# não é, e o arquivo é removido no cleanup após ser copiado para o host.
REMOTE_ENV="${LAB_OUTPUT_FILE:-/tmp/lab-secrets.env}"

# Repassa variáveis LAB_* exportadas no host (LAB_USER_*, LAB_PROJECT_*, ...).
docker_env=()
while IFS= read -r var; do
  docker_env+=(-e "$var")
done < <(compgen -e | grep -E '^LAB_' || true)

if [[ "$FORCE" -eq 1 ]]; then
  docker_env+=(-e 'LAB_FORCE_RECREATE=true')
fi

# Chave pública SSH do host (para push via SSH). Use LAB_SSH_KEY_FILE para
# apontar outro arquivo ou LAB_SSH_KEY_FILE="" para desabilitar.
SSH_KEY_FILE="${LAB_SSH_KEY_FILE-${HOME:-}/.ssh/id_ed25519.pub}"
copy_ssh_key=0
if [[ -n "$SSH_KEY_FILE" ]]; then
  if [[ -f "$SSH_KEY_FILE" ]]; then
    copy_ssh_key=1
  else
    echo "⚠️  Chave SSH não encontrada em '$SSH_KEY_FILE'; o push via SSH exigirá cadastro manual." >&2
  fi
fi

cleanup() {
  docker exec "$CONTAINER" rm -f \
    "$REMOTE_SCRIPT" "$REMOTE_SSH_KEY" "$REMOTE_ENV" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "▶ Copiando lab-setup.rb para o container '$CONTAINER'..."
docker cp "$LOCAL_SCRIPT" "${CONTAINER}:${REMOTE_SCRIPT}"

if [[ "$copy_ssh_key" -eq 1 ]]; then
  echo "▶ Copiando chave SSH pública ($SSH_KEY_FILE)..."
  docker cp "$SSH_KEY_FILE" "${CONTAINER}:${REMOTE_SSH_KEY}"
  docker_env+=(-e "LAB_SSH_PUBLIC_KEY_FILE=${REMOTE_SSH_KEY}")
fi

echo '▶ Executando (gitlab-rails runner)...'
status=0
docker exec "${docker_env[@]}" "$CONTAINER" gitlab-rails runner "$REMOTE_SCRIPT" || status=$?

echo '▶ Extraindo .env...'
mkdir -p "$OUTPUT_DIR"
tmp_env="${OUTPUT_DIR}/lab-secrets.env.tmp.$$"

# Mesmo se o runner falhar, tenta copiar: o script grava os tokens em disco
# logo após criá-los, e eles não são recuperáveis depois.
if docker cp "${CONTAINER}:${REMOTE_ENV}" "$tmp_env" 2>/dev/null; then
  chmod 600 "$tmp_env"
  mv "$tmp_env" "${OUTPUT_DIR}/lab-secrets.env"

  echo
  echo "✅ Segredos em: ${OUTPUT_DIR}/lab-secrets.env"
  echo
  echo 'Conteúdo (segredos mascarados):'
  sed -E 's/^([A-Z_]*(_TOKEN|_PAT|_PASSWORD))=.*/\1=<redacted>/' \
    "${OUTPUT_DIR}/lab-secrets.env"
else
  rm -f "$tmp_env"
  echo "WARN: ${REMOTE_ENV} não encontrado no container." >&2
  if [[ "$status" -eq 0 ]]; then
    status=1
  fi
fi

if [[ "$status" -ne 0 ]]; then
  echo "ERROR: setup terminou com código ${status}." >&2
fi
exit "$status"
