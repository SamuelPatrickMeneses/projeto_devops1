#!/usr/bin/env bash
# Sobe o laboratório completo na ordem correta:
#   certificados -> GitLab/DNS -> setup do lab -> DNS do host -> runner ->
#   admin/token do Coolify.
#
# Uso:
#   ./lab-up.sh [opções]
#
# Opções:
#   --uuid UUID          UUID do recurso/aplicação do Coolify para o deploy
#   --tag TAG            Tag de recursos do Coolify (alternativa ao UUID)
#   --skip-certs         Não gera certificados (falha se estiverem ausentes)
#   --regen-certs        Regenera os certificados mesmo se já existirem
#   --skip-dns           Não configura o DNS no host
#   --skip-runner        Não cria/atualiza o gitlab-runner
#   --skip-coolify       Não configura admin/token do Coolify
#   -h, --help           Esta ajuda
#
# Exemplos:
#   ./lab-up.sh
#   ./lab-up.sh --uuid abc123
#   ./lab-up.sh --tag production
#   ./lab-up.sh --skip-certs --skip-dns
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SKIP_CERTS=0
REGEN_CERTS=0
SKIP_DNS=0
SKIP_RUNNER=0
SKIP_COOLIFY=0
COOLIFY_RESOURCE_UUID=""
COOLIFY_RESOURCE_TAG=""
CERTS_REGENERATED=0

log()  { printf '▶ %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --uuid)
      [[ $# -ge 2 ]] || die "--uuid exige um valor"
      COOLIFY_RESOURCE_UUID="$2"; shift
      ;;
    --uuid=*) COOLIFY_RESOURCE_UUID="${1#--uuid=}" ;;
    --tag)
      [[ $# -ge 2 ]] || die "--tag exige um valor"
      COOLIFY_RESOURCE_TAG="$2"; shift
      ;;
    --tag=*) COOLIFY_RESOURCE_TAG="${1#--tag=}" ;;
    --skip-certs) SKIP_CERTS=1 ;;
    --regen-certs) REGEN_CERTS=1 ;;
    --skip-dns) SKIP_DNS=1 ;;
    --skip-runner) SKIP_RUNNER=1 ;;
    --skip-coolify) SKIP_COOLIFY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

[[ -z "$COOLIFY_RESOURCE_UUID" || -z "$COOLIFY_RESOURCE_TAG" ]] \
  || die "use --uuid ou --tag, não os dois"
[[ "$SKIP_CERTS" -eq 0 || "$REGEN_CERTS" -eq 0 ]] \
  || die "use --skip-certs ou --regen-certs, não os dois"

command -v docker >/dev/null 2>&1 || die "docker não encontrado"
docker network inspect coolify >/dev/null 2>&1 \
  || die "rede Docker 'coolify' não encontrada; suba a stack do Coolify primeiro"

# ---------------------------------------------------------------------------
# 1. Certificados
# ---------------------------------------------------------------------------
if [[ "$REGEN_CERTS" -eq 1 ]]; then
  log "Regenerando certificados..."
  ./ci/makeca.sh
  CERTS_REGENERATED=1
elif [[ ! -f ci/ca/cert.pem || ! -f ci/ca/rootCA.pem ]]; then
  if [[ "$SKIP_CERTS" -eq 1 ]]; then
    die "certificados ausentes em ci/ca/ (remova --skip-certs ou rode ./ci/makeca.sh)"
  fi
  log "Certificados ausentes; gerando..."
  ./ci/makeca.sh
  CERTS_REGENERATED=1
elif ! openssl x509 -in ci/ca/cert.pem -noout -text 2>/dev/null \
       | grep -Eq 'DNS:gitlab([,[:space:]]|$)'; then
  if [[ "$SKIP_CERTS" -eq 1 ]]; then
    warn "certificado sem SAN 'gitlab'; o runner pode falhar no registro interno."
  else
    log "Certificado sem SAN 'gitlab'; regenerando..."
    ./ci/makeca.sh
    CERTS_REGENERATED=1
  fi
else
  log "Certificados existentes em ci/ca/ (use --regen-certs para recriar)."
fi

# ---------------------------------------------------------------------------
# 2. GitLab + DNS local
# ---------------------------------------------------------------------------
log "Subindo GitLab e dnsmasq..."
docker compose -f ci/docker-compose.yml up -d

# O certificado é montado como arquivo; se ele foi regenerado com o GitLab
# já rodando, o nginx precisa ser reiniciado para carregar o novo SAN.
if [[ "$CERTS_REGENERATED" -eq 1 ]] \
   && docker inspect gitlab >/dev/null 2>&1 \
   && [[ "$(docker inspect -f '{{.State.Running}}' gitlab 2>/dev/null)" == "true" ]]; then
  log "Reiniciando GitLab para carregar os novos certificados..."
  docker restart gitlab >/dev/null
fi

# ---------------------------------------------------------------------------
# 3. Setup do GitLab (usuário/projeto/runner/PAT)
# ---------------------------------------------------------------------------
log "Executando setup do GitLab..."
./ci/run-lab-setup.sh

# ---------------------------------------------------------------------------
# 4. DNS do host (necessário para scripts host-side, ex.: coolify-token.sh)
# ---------------------------------------------------------------------------
if [[ "$SKIP_DNS" -eq 0 ]]; then
  log "Configurando DNS local no host..."
  ./ci/dns-local_registre.sh
else
  warn "DNS do host não configurado (--skip-dns)."
  if ! getent hosts gitlab.local >/dev/null 2>&1; then
    warn "gitlab.local não resolve; o coolify-token.sh pode falhar no host."
  fi
fi

# ---------------------------------------------------------------------------
# 5. Runner
# ---------------------------------------------------------------------------
if [[ "$SKIP_RUNNER" -eq 0 ]]; then
  log "Configurando gitlab-runner..."
  ./ci/runner-setup.sh
else
  warn "Runner não configurado (--skip-runner)."
fi

# ---------------------------------------------------------------------------
# 6. Coolify: admin + token + variáveis do projeto
# ---------------------------------------------------------------------------
if [[ "$SKIP_COOLIFY" -eq 0 ]]; then
  if docker inspect coolify >/dev/null 2>&1 \
     && [[ "$(docker inspect -f '{{.State.Running}}' coolify 2>/dev/null)" == "true" ]]; then
    log "Garantindo admin do Coolify..."
    ./ci/coolify-create-admin.sh

    token_args=()

    # coolify-token.sh roda no host. Se o DNS de gitlab.local não estiver
    # disponível, usa o nome interno do container com --resolve para o loopback.
    if ! getent hosts gitlab.local >/dev/null 2>&1; then
      internal_url="$(sed -n "s/^GITLAB_INTERNAL_URL='\(.*\)'$/\1/p" \
        ci/secrets/lab-secrets.env 2>/dev/null | tail -n 1)"
      internal_url="${internal_url:-https://gitlab:8443}"
      hostport="${internal_url#*://}"
      hostport="${hostport%%/*}"
      host="${hostport%%:*}"
      if [[ "$hostport" == *:* ]]; then
        port="${hostport##*:}"
      else
        port=443
      fi
      warn "gitlab.local não resolve; usando $internal_url via --resolve ${host}:${port}:127.0.0.1"
      token_args+=(--gitlab-url "$internal_url" --gitlab-resolve "${host}:${port}:127.0.0.1")
    fi

    [[ -n "$COOLIFY_RESOURCE_UUID" ]] && token_args+=(--uuid "$COOLIFY_RESOURCE_UUID")
    [[ -n "$COOLIFY_RESOURCE_TAG" ]] && token_args+=(--tag "$COOLIFY_RESOURCE_TAG")

    if [[ ${#token_args[@]} -eq 0 ]]; then
      warn "Sem --uuid/--tag: o token será criado, mas o job de deploy não terá alvo."
    fi

    log "Configurando token e variáveis do Coolify no GitLab..."
    ./ci/coolify-token.sh "${token_args[@]}"
  else
    warn "Container 'coolify' não está rodando; pulando admin/token do Coolify."
  fi
else
  warn "Configuração do Coolify ignorada (--skip-coolify)."
fi

printf '\n'
ok "Laboratório pronto."
printf '   GitLab: https://gitlab.local:8443\n'
if [[ "$SKIP_RUNNER" -eq 0 ]]; then
  printf '   Runner: gitlab-runner\n'
else
  printf '   Runner: não configurado (--skip-runner)\n'
fi
printf '   Segredos: ci/secrets/\n'
if [[ -n "$COOLIFY_RESOURCE_UUID" ]]; then
  printf '   Deploy Coolify: uuid=%s\n' "$COOLIFY_RESOURCE_UUID"
elif [[ -n "$COOLIFY_RESOURCE_TAG" ]]; then
  printf '   Deploy Coolify: tag=%s\n' "$COOLIFY_RESOURCE_TAG"
else
  printf '   Deploy Coolify: sem alvo (use --uuid ou --tag)\n'
fi
