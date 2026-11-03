#!/bin/bash
set -euo pipefail

NETWORK="${COOLIFY_NETWORK:-coolify}"
CERT_DIR="./ci/ca"
PROXY_DYNAMIC="/data/coolify/proxy/dynamic"
PROXY_CERTS="${PROXY_DYNAMIC}/certs"

# Domínios base + nomes dos containers que compartilham a rede do Coolify.
# Os containers do Coolify não estão no nosso compose, mas precisam de SAN
# para serem acessados por nome dentro da rede.
DOMAINS=(
  gitlab.local
  coolify.local
  localhost
  '*.local'

  # Stack do Coolify (nomes fixos do compose oficial)
  coolify
  coolify-db
  coolify-redis
  coolify-realtime
  coolify-proxy

  # Nosso GitLab (ci/docker-compose.yml)
  gitlab
)

# Domínios extras: EXTRA_DOMAINS="app.local outro.local"
if [[ -n "${EXTRA_DOMAINS:-}" ]]; then
  IFS=', ' read -r -a EXTRA <<< "$EXTRA_DOMAINS"
  DOMAINS+=("${EXTRA[@]}")
fi

# Descobre dinamicamente todos os containers ligados à rede (inclusive parados),
# cobrindo aplicações criadas pelo Coolify e novos containers.
if command -v docker >/dev/null 2>&1; then
  if docker network inspect "$NETWORK" >/dev/null 2>&1; then
    while IFS= read -r name; do
      [[ -n "$name" ]] && DOMAINS+=("$name")
    done < <(docker ps -a --filter "network=${NETWORK}" --format '{{.Names}}' 2>/dev/null || true)
  else
    echo "⚠️  Não foi possível inspecionar a rede '${NETWORK}' (inexistente ou sem permissão); usando apenas a lista estática."
  fi
else
  echo "⚠️  docker não encontrado; usando apenas a lista estática."
fi

# Remove vazios e duplicados mantendo a ordem.
mapfile -t DOMAINS < <(printf '%s\n' "${DOMAINS[@]}" | awk 'NF && !seen[$0]++')

echo "🔐 Gerando certificados para: ${DOMAINS[*]}"
export CAROOT="${CERT_DIR}/"
mkdir -p "${CERT_DIR}"
mkcert -install

mkcert \
  -cert-file "${CERT_DIR}/cert.pem" \
  -key-file  "${CERT_DIR}/key.pem" \
  "${DOMAINS[@]}"

echo "📄 Criando config dinâmica do Traefik..."
cat > "${CERT_DIR}/z-local-certs.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /traefik/dynamic/certs/coolify.local.crt
      keyFile:  /traefik/dynamic/certs/coolify.local.key
  stores:
    default:
      defaultCertificate:
        certFile: /traefik/dynamic/certs/coolify.local.crt
        keyFile:  /traefik/dynamic/certs/coolify.local.key
EOF

echo "📦 Copiando para o proxy do Coolify..."
sudo mkdir -p "${PROXY_CERTS}"
sudo cp "${CERT_DIR}/cert.pem"           "${PROXY_CERTS}/coolify.local.crt"
sudo cp "${CERT_DIR}/key.pem"            "${PROXY_CERTS}/coolify.local.key"
sudo cp "${CERT_DIR}/z-local-certs.yaml" "${PROXY_DYNAMIC}/z-local-certs.yaml"

sudo chmod 644 "${PROXY_CERTS}/coolify.local.crt"
sudo chmod 600 "${PROXY_CERTS}/coolify.local.key"

echo "🔄 Reiniciando proxy..."
docker restart coolify-proxy

echo "✓ Certificados em ${CAROOT}"
echo "✓ Proxy reiniciado"
