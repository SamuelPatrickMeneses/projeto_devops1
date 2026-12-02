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
  gitlab.test
  coolify.test
  todo.test
  localhost
  '*.test'

  # Stack do Coolify (nomes fixos do compose oficial)
  coolify
  coolify-db
  coolify-redis
  coolify-realtime
  coolify-proxy

  # Nosso GitLab (ci/docker-compose.yml)
  gitlab
)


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

#echo "📄 Criando config dinâmica do Traefik..."
#cat > "${CERT_DIR}/z-local-certs.yaml" <<'EOF'
#tls:
#  certificates:
#    - certFile: /traefik/dynamic/certs/coolify.test.crt
#      keyFile:  /traefik/dynamic/certs/coolify.test.key
#  stores:
#    default:
#      defaultCertificate:
#        certFile: /traefik/dynamic/certs/coolify.test.crt
#        keyFile:  /traefik/dynamic/certs/coolify.test.key
#EOF

echo "📦 Copiando para o proxy do Coolify..."
sudo mkdir -p "${PROXY_CERTS}"
sudo cp "${CERT_DIR}/cert.pem"           "${PROXY_CERTS}/coolify.test.crt"
sudo cp "${CERT_DIR}/key.pem"            "${PROXY_CERTS}/coolify.test.key"
sudo cp "${CERT_DIR}/z-test-certs.yaml" "${PROXY_DYNAMIC}/z-local-certs.yaml"

sudo chmod 644 "${PROXY_CERTS}/coolify.test.crt"
sudo chmod 600 "${PROXY_CERTS}/coolify.test.key"

proxy_restarted=0
if docker inspect coolify-proxy >/dev/null 2>&1; then
  echo "🔄 Reiniciando proxy..."
  docker restart coolify-proxy
  proxy_restarted=1
else
  echo "⚠️  Container coolify-proxy não existe; os certificados foram copiados."
  echo "   Inicie/instale o Coolify antes de usar os domínios .test."
fi

echo "✓ Certificados em ${CAROOT}"
if [[ "$proxy_restarted" -eq 1 ]]; then
  echo "✓ Proxy reiniciado"
else
  echo "✓ Proxy pendente de inicialização"
fi
