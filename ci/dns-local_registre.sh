#!/bin/bash
# Aponta o systemd-resolved para o dnsmasq local e encaminha *.local para ele.
set -euo pipefail

NETWORK="${COOLIFY_NETWORK:-coolify}"
DNS_ADDR="${LAB_DNS_ADDR:-127.0.0.1}"

command -v docker >/dev/null 2>&1 || { echo "ERROR: docker não encontrado" >&2; exit 1; }
docker network inspect "$NETWORK" >/dev/null 2>&1 \
  || { echo "ERROR: rede '$NETWORK' não encontrada" >&2; exit 1; }

# A interface do systemd-resolved é o bridge do Docker (br-<12 chars do ID>),
# não o nome da rede.
NET_ID="$(docker network inspect "$NETWORK" --format '{{.Id}}')"
IFACE="br-${NET_ID:0:12}"

ip link show "$IFACE" >/dev/null 2>&1 \
  || { echo "ERROR: interface '$IFACE' não encontrada (suba o dnsmasq antes)" >&2; exit 1; }

if command -v dig >/dev/null 2>&1; then
  if ! dig +short +time=2 +tries=1 "@${DNS_ADDR}" gitlab.local A | grep -q '^127\.0\.0\.1$'; then
    echo "⚠️  O DNS em ${DNS_ADDR}:53 não respondeu por gitlab.local; verificando mesmo assim." >&2
  fi
fi

echo "🔗 Apontando ${IFACE} para ${DNS_ADDR} (domínio ~local)"
sudo resolvectl dns "$IFACE" "$DNS_ADDR"
sudo resolvectl domain "$IFACE" "~local"
sudo resolvectl flush-caches

echo "✓ Resolução local configurada"
if command -v resolvectl >/dev/null 2>&1; then
  resolvectl query gitlab.local || true
  resolvectl query coolify.local || true
fi
