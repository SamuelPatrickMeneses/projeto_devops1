#!/usr/bin/env bash
#
# Workaround: injeta entradas de /etc/hosts nos containers do Coolify
# para permitir resolução do GitLab via nome de container/rede Docker.
#
# Uso:
#   ./ci/docker-dns-inject.sh
#
# Observação: não persiste após reiniciar/recriar containers.
set -euo pipefail

CONTAINERS=("coolify" "gitlab-runner" "coolify-db" "coolify-redis" "coolify-proxy")
ALIASES="gitlab gitlab.test gitlab.local"

if ! docker ps --format '{{.Names}}' | grep -qx 'gitlab'; then
  echo "ERRO: container 'gitlab' não está rodando. Suba-o primeiro (ex.: docker compose -f ci/docker-compose.yml up -d gitlab)."
  exit 1
fi

GITLAB_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' gitlab)
if [ -z "$GITLAB_IP" ]; then
  echo "ERRO: não foi possível obter o IP do container 'gitlab'."
  exit 1
fi

echo "IP do gitlab na rede Docker: ${GITLAB_IP}"

for c in "${CONTAINERS[@]}"; do
  if docker ps --format '{{.Names}}' | grep -qx "${c}"; then
    echo "Injetando DNS em ${c}..."
    docker exec "${c}" sh -c "echo '${GITLAB_IP} ${ALIASES}' >> /etc/hosts" || true
  else
    echo "AVISO: container '${c}' não encontrado, pulando."
  fi
done

echo "Concluído. Teste novamente o deploy do Coolify."
