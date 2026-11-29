#!/usr/bin/env bash
# Cria (ou reutiliza) o API token do Coolify, salva em ci/secrets/coolify.env
# e registra as variáveis no projeto GitLab.
#
# O Runner não conversa com o Coolify: o job "deploy" do .gitlab-ci.yml faz
# POST /api/v1/deploy com Bearer token. Este script só prepara o token e as
# variáveis de CI/CD.
#
# Uso:
#   ./ci/coolify-token.sh [opções]
#
# Opções:
#   --force                 Revoga/cria um token novo (o padrão reutiliza o .env)
#   --no-register           Só gera/salva o token; não chama a API do GitLab
#   --allow-unmasked        Se o GitLab recusar mascarar, registra COOLIFY_TOKEN
#                           sem máscara (menos seguro; só para laboratório)
#   --env ARQUIVO           Arquivo de saída (padrão: ci/secrets/coolify.env)
#   --no-env                Não carrega o coolify.env existente
#   --url URL               URL do Coolify usada pelos jobs (padrão: http://coolify:8080)
#   --host-url URL          URL do Coolify vista do host (padrão: http://127.0.0.1:8000)
#   --gitlab-url URL        URL da API do GitLab (padrão: GITLAB_URL do lab-secrets.env)
#   --gitlab-resolve H:P:A  Resolve H para A no curl (ex.: gitlab:8443:127.0.0.1)
#   --uuid UUID             UUID do recurso/aplicação no Coolify
#   --tag TAG               Tag de recursos no Coolify (alternativa ao UUID)
#   --token-name NOME       Nome do token no Coolify (padrão: gitlab-ci-deploy)
#   --abilities LISTA       Abilities separadas por vírgula
#                           (padrão: read,write,deploy)
#   --write                 Adiciona a ability write à lista
#   --days N                Expiração em dias (padrão: nunca)
#   --user-email EMAIL      Usuário dono do token (padrão: primeiro usuário)
#   --team-id ID            Time do token (padrão: primeiro time do usuário)
#   --project-id ID         ID do projeto GitLab (senão usa GITLAB_PROJECT_ID/PROJECT_ID)
#   -h, --help              Esta ajuda
#
# Pré-requisitos:
#   - Containers "coolify" e "coolify-db" rodando.
#   - Primeiro admin do Coolify já registrado via ./ci/coolify-create-admin.sh.
#   - Para registrar no GitLab: ci/secrets/lab-secrets.env com GITLAB_URL,
#     GITLAB_PAT e PROJECT_FULL_PATH (ou GITLAB_PROJECT_ID).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LAB_SECRETS_FILE="${LAB_SECRETS_FILE:-${SCRIPT_DIR}/secrets/lab-secrets.env}"

DEFAULT_ENV_FILE="${SCRIPT_DIR}/secrets/coolify.env"
ENV_FILE=""
LOAD_ENV=1
FORCE=0
REGISTER=1
ALLOW_UNMASKED=0

COOLIFY_CONTAINER="${COOLIFY_CONTAINER:-coolify}"
COOLIFY_TOKEN_NAME="${COOLIFY_TOKEN_NAME:-gitlab-ci-deploy}"
COOLIFY_TOKEN_ABILITIES="${COOLIFY_TOKEN_ABILITIES:-read,write,deploy,delete}"
COOLIFY_TOKEN_WRITE=0
ALLOWED_TOKEN_ABILITIES="read read:sensitive write write:sensitive deploy delete root"
COOLIFY_TOKEN_DAYS="${COOLIFY_TOKEN_DAYS:-}"
COOLIFY_USER_EMAIL="${COOLIFY_USER_EMAIL:-}"
COOLIFY_TEAM_ID="${COOLIFY_TEAM_ID:-}"
COOLIFY_RESOURCE_UUID="${COOLIFY_RESOURCE_UUID:-}"
COOLIFY_RESOURCE_TAG="${COOLIFY_RESOURCE_TAG:-}"

GITLAB_PROJECT_ID="${GITLAB_PROJECT_ID:-${PROJECT_ID:-}}"
GITLAB_VARIABLE_PROTECTED="${GITLAB_VARIABLE_PROTECTED:-false}"

log()  { printf '▶ %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }

normalize_abilities() {
  local raw="$1" item out=""
  local -a parts
  IFS=',' read -r -a parts <<< "$raw"
  for item in "${parts[@]}"; do
    item="${item//[[:space:]]/}"
    [[ -n "$item" ]] || continue
    case " $ALLOWED_TOKEN_ABILITIES " in
      *" $item "*) ;;
      *) die "ability inválida: $item (permitidas: $ALLOWED_TOKEN_ABILITIES)" ;;
    esac
    case ",$out," in
      *",$item,"*) ;;
      *) out="${out:+$out,}$item" ;;
    esac
  done
  [[ -n "$out" ]] || die "a lista de abilities não pode ficar vazia"
  printf '%s' "$out"
}

usage() {
  sed -n '2,39p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------------------
# Carrega .env (Coolify e segredos do GitLab) antes de aplicar os argumentos.
# ---------------------------------------------------------------------------
ARGS=("$@")
for ((i = 0; i < ${#ARGS[@]}; i++)); do
  case "${ARGS[$i]}" in
    --env) ENV_FILE="${ARGS[$((i + 1))]:-}" ;;
    --env=*) ENV_FILE="${ARGS[$i]#--env=}" ;;
    --no-env) LOAD_ENV=0 ;;
  esac
done
ENV_FILE="${ENV_FILE:-$DEFAULT_ENV_FILE}"

load_env() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
}

# Segredos do GitLab: usados apenas para registrar as variáveis.
load_env "$LAB_SECRETS_FILE"
# Token existente: preservado, a menos que --force.
if [[ "$LOAD_ENV" -eq 1 ]]; then
  load_env "$ENV_FILE"
fi

# URL usada pelos jobs do GitLab. O job roda na rede Docker "coolify",
# então deve usar o nome do container, não o domínio do host.
COOLIFY_CI_URL="${COOLIFY_CI_URL:-http://coolify:8080}"
COOLIFY_HOST_URL="${COOLIFY_HOST_URL:-http://127.0.0.1:8000}"

# URL usada para registrar as variáveis no GitLab. Por padrão usa GITLAB_URL
# (host/DNS). Para usar o nome do container sem DNS, passe:
#   --gitlab-url https://gitlab:8443 --gitlab-resolve gitlab:8443:127.0.0.1
GITLAB_API_URL="${GITLAB_API_URL:-${GITLAB_URL:-}}"
GITLAB_RESOLVE="${GITLAB_RESOLVE:-}"

# ---------------------------------------------------------------------------
# Argumentos (sobrescrevem o .env).
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --no-register) REGISTER=0 ;;
    --allow-unmasked) ALLOW_UNMASKED=1 ;;
    --no-env) LOAD_ENV=0 ;;
    --env)
      [[ $# -ge 2 ]] || die "--env exige um caminho"
      ENV_FILE="$2"; shift
      ;;
    --env=*) ENV_FILE="${1#--env=}" ;;
    --url)
      [[ $# -ge 2 ]] || die "--url exige um valor"
      COOLIFY_CI_URL="$2"; shift
      ;;
    --url=*) COOLIFY_CI_URL="${1#--url=}" ;;
    --host-url)
      [[ $# -ge 2 ]] || die "--host-url exige um valor"
      COOLIFY_HOST_URL="$2"; shift
      ;;
    --host-url=*) COOLIFY_HOST_URL="${1#--host-url=}" ;;
    --gitlab-url)
      [[ $# -ge 2 ]] || die "--gitlab-url exige um valor"
      GITLAB_API_URL="$2"; shift
      ;;
    --gitlab-url=*) GITLAB_API_URL="${1#--gitlab-url=}" ;;
    --gitlab-resolve)
      [[ $# -ge 2 ]] || die "--gitlab-resolve exige um valor HOST:PORT:ADDR"
      GITLAB_RESOLVE="$2"; shift
      ;;
    --gitlab-resolve=*) GITLAB_RESOLVE="${1#--gitlab-resolve=}" ;;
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
    --token-name)
      [[ $# -ge 2 ]] || die "--token-name exige um valor"
      COOLIFY_TOKEN_NAME="$2"; shift
      ;;
    --token-name=*) COOLIFY_TOKEN_NAME="${1#--token-name=}" ;;
    --abilities)
      [[ $# -ge 2 ]] || die "--abilities exige uma lista"
      COOLIFY_TOKEN_ABILITIES="$2"; shift
      ;;
    --abilities=*) COOLIFY_TOKEN_ABILITIES="${1#--abilities=}" ;;
    --write) COOLIFY_TOKEN_WRITE=1 ;;
    --days)
      [[ $# -ge 2 ]] || die "--days exige um valor"
      COOLIFY_TOKEN_DAYS="$2"; shift
      ;;
    --days=*) COOLIFY_TOKEN_DAYS="${1#--days=}" ;;
    --user-email)
      [[ $# -ge 2 ]] || die "--user-email exige um valor"
      COOLIFY_USER_EMAIL="$2"; shift
      ;;
    --user-email=*) COOLIFY_USER_EMAIL="${1#--user-email=}" ;;
    --team-id)
      [[ $# -ge 2 ]] || die "--team-id exige um valor"
      COOLIFY_TEAM_ID="$2"; shift
      ;;
    --team-id=*) COOLIFY_TEAM_ID="${1#--team-id=}" ;;
    --project-id)
      [[ $# -ge 2 ]] || die "--project-id exige um valor"
      GITLAB_PROJECT_ID="$2"; shift
      ;;
    --project-id=*) GITLAB_PROJECT_ID="${1#--project-id=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

# Normaliza barras finais para não gerar // na API.
COOLIFY_CI_URL="${COOLIFY_CI_URL%/}"
COOLIFY_HOST_URL="${COOLIFY_HOST_URL%/}"
GITLAB_API_URL="${GITLAB_API_URL%/}"

if [[ "$COOLIFY_TOKEN_WRITE" -eq 1 ]]; then
  COOLIFY_TOKEN_ABILITIES="${COOLIFY_TOKEN_ABILITIES},write"
fi
COOLIFY_TOKEN_ABILITIES="$(normalize_abilities "$COOLIFY_TOKEN_ABILITIES")" || exit 1

if [[ -n "$COOLIFY_TOKEN_DAYS" && ! "$COOLIFY_TOKEN_DAYS" =~ ^[0-9]+$ ]]; then
  die "--days deve ser um número inteiro"
fi

# ---------------------------------------------------------------------------
# Pré-requisitos.
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker não encontrado"
command -v curl >/dev/null 2>&1 || die "curl não encontrado"
command -v base64 >/dev/null 2>&1 || die "base64 não encontrado"

docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true \
  || die "container '$COOLIFY_CONTAINER' não está rodando"

tinker() {
  docker exec "$COOLIFY_CONTAINER" php artisan tinker --execute="$1"
}

# ---------------------------------------------------------------------------
# Estado do Coolify: precisa de um admin e da API habilitada.
# ---------------------------------------------------------------------------
user_count_raw="$(tinker 'echo "COUNT=".\App\Models\User::count();' 2>/dev/null || true)"
user_count="$(printf '%s\n' "$user_count_raw" | sed -n 's/^COUNT=//p' | tail -n 1 | tr -cd '0-9')"
[[ -n "$user_count" ]] || die "não foi possível consultar usuários do Coolify"

if [[ "$user_count" -eq 0 ]]; then
  die "Coolify ainda não tem usuário. Rode ./ci/coolify-create-admin.sh e tente novamente."
fi

log "Habilitando API Access no Coolify..."
enable_out="$(tinker '
$s = \App\Models\InstanceSettings::first();
if (! $s) { fwrite(STDERR, "NO_SETTINGS\n"); exit(1); }
$s->is_api_enabled = true;
$s->save();
echo "API_ENABLED=".($s->is_api_enabled ? "1" : "0");
' 2>&1)" || {
  printf '%s\n' "$enable_out" >&2
  die "falha ao habilitar a API do Coolify"
}
printf '%s' "$enable_out" | grep -q 'API_ENABLED=1' \
  || die "o Coolify não confirmou a habilitação da API"
docker exec "$COOLIFY_CONTAINER" php artisan config:clear >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# Token: reutiliza o existente, exceto com --force.
# ---------------------------------------------------------------------------
token="${COOLIFY_TOKEN:-}"

if [[ "$FORCE" -eq 0 && -n "$token" ]]; then
  log "Reutilizando COOLIFY_TOKEN de $ENV_FILE (use --force para recriar)"
  warn "O token existente não tem as abilities alteradas; use --force --write para recriar com escrita."
else
  log "Criando token '$COOLIFY_TOKEN_NAME' no Coolify (abilities: $COOLIFY_TOKEN_ABILITIES)..."

  php_code=$(cat <<'PHP'
$email = getenv('COOLIFY_USER_EMAIL');
$user = ($email !== false && $email !== '')
    ? \App\Models\User::where('email', $email)->first()
    : \App\Models\User::orderBy('id')->first();
if (! $user) { fwrite(STDERR, "NO_USER\n"); exit(1); }

$teamIdRaw = getenv('COOLIFY_TEAM_ID');
$team = ($teamIdRaw !== false && $teamIdRaw !== '')
    ? \App\Models\Team::find((int) $teamIdRaw)
    : $user->teams()->orderBy('id')->first();
if (! $team) { fwrite(STDERR, "NO_TEAM\n"); exit(1); }

if (method_exists($user, 'isAdminOfTeam') && ! $user->isAdminOfTeam((int) $team->id)) {
    fwrite(STDERR, "NOT_TEAM_ADMIN\n"); exit(1);
}

$name = getenv('COOLIFY_TOKEN_NAME') ?: 'gitlab-ci-deploy';
if (getenv('COOLIFY_FORCE') === '1') {
    $user->tokens()->where('name', $name)->delete();
}

$daysRaw = getenv('COOLIFY_TOKEN_DAYS');
$expires = ($daysRaw !== false && $daysRaw !== '')
    ? now()->addDays((int) $daysRaw)
    : null;

$abilitiesRaw = getenv('COOLIFY_TOKEN_ABILITIES') ?: 'read,write,deploy';
$abilities = array_values(array_filter(array_map('trim', explode(',', $abilitiesRaw))));
if (empty($abilities)) { fwrite(STDERR, "NO_ABILITIES\n"); exit(1); }

$newToken = $user->createToken($name, $abilities, $expires, (int) $team->id);
echo "ABILITIES=".implode(',', $abilities)."\n";
echo "TOKEN=".$newToken->plainTextToken."\n";
PHP
)

  token_out="$(docker exec \
    -e "COOLIFY_USER_EMAIL=${COOLIFY_USER_EMAIL}" \
    -e "COOLIFY_TEAM_ID=${COOLIFY_TEAM_ID}" \
    -e "COOLIFY_TOKEN_NAME=${COOLIFY_TOKEN_NAME}" \
    -e "COOLIFY_TOKEN_ABILITIES=${COOLIFY_TOKEN_ABILITIES}" \
    -e "COOLIFY_TOKEN_DAYS=${COOLIFY_TOKEN_DAYS}" \
    -e "COOLIFY_FORCE=${FORCE}" \
    "$COOLIFY_CONTAINER" php artisan tinker --execute="$php_code" 2>&1)" || {
    printf '%s\n' "$token_out" >&2
    die "falha ao criar o token no Coolify"
  }

  token="$(printf '%s\n' "$token_out" | sed -n 's/^TOKEN=//p' | tail -n 1 | tr -d '\r')"
  [[ "$token" =~ ^[0-9]+\|[^[:space:]]+$ ]] \
    || { printf '%s\n' "$token_out" >&2; die "saída inesperada ao criar o token"; }
  ok "Token criado (id=${token%%|*}, abilities=$COOLIFY_TOKEN_ABILITIES, hash=***)"
fi

token_b64="$(printf '%s' "$token" | base64 | tr -d '\n')"

# ---------------------------------------------------------------------------
# Persistência imediata (o token não é recuperável depois).
# ---------------------------------------------------------------------------
write_kv() {
  local key="$1" value="$2"
  [[ "$value" != *"'"* ]] || die "valor de $key contém aspas simples; não é seguro gravar"
  [[ "$value" != *$'\n'* ]] || die "valor de $key contém quebra de linha"
  printf "%s='%s'\n" "$key" "$value"
}

write_env() {
  local dir tmp
  dir="$(dirname "$ENV_FILE")"
  umask 077
  mkdir -p "$dir"
  tmp="${ENV_FILE}.tmp.$$"
  umask 077
  {
    printf '# Gerado por ci/coolify-token.sh em %s\n' "$(date -u +%FT%TZ)"
    printf '# NÃO COMITAR: ci/secrets/ está no .gitignore\n\n'
    write_kv COOLIFY_URL "$COOLIFY_CI_URL"
    write_kv COOLIFY_HOST_URL "$COOLIFY_HOST_URL"
    write_kv COOLIFY_TOKEN "$token"
    write_kv COOLIFY_TOKEN_B64 "$token_b64"
    write_kv COOLIFY_RESOURCE_UUID "$COOLIFY_RESOURCE_UUID"
    write_kv COOLIFY_RESOURCE_TAG "$COOLIFY_RESOURCE_TAG"
  } > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

write_env
ok "Segredos gravados em $ENV_FILE (0600)"

# ---------------------------------------------------------------------------
# Verificação do token contra o Coolify (host).
# ---------------------------------------------------------------------------
verify_token() {
  local body code
  body="$(mktemp)"
  code="$(curl --silent --show-error --max-time 15 \
    --output "$body" --write-out '%{http_code}' \
    --header "Authorization: Bearer $token" \
    --header 'Accept: application/json' \
    "$COOLIFY_HOST_URL/api/v1/version" 2>/dev/null || true)"

  case "$code" in
    200)
      ok "Token validado em $COOLIFY_HOST_URL/api/v1/version"
      ;;
    401)
      cat "$body" >&2; rm -f "$body"
      die "Coolify rejeitou o token (401). Use --force para criar outro."
      ;;
    403)
      cat "$body" >&2; rm -f "$body"
      die "API recusou o token (403). Verifique API Access e se o usuário é admin do time."
      ;;
    000|"")
      warn "não foi possível validar o token em $COOLIFY_HOST_URL; o token foi salvo."
      warn "ajuste --host-url se o Coolify não estiver em 127.0.0.1:8000."
      ;;
    *)
      cat "$body" >&2; rm -f "$body"
      die "resposta inesperada do Coolify (HTTP $code)."
      ;;
  esac
  rm -f "$body"
}

verify_token

# ---------------------------------------------------------------------------
# Registro das variáveis no GitLab (tags do projeto).
# ---------------------------------------------------------------------------
if [[ "$REGISTER" -eq 0 ]]; then
  warn "registro no GitLab desabilitado (--no-register)."
  printf '\nVariáveis para cadastrar manualmente no projeto:\n'
  printf '  COOLIFY_URL=%s\n' "$COOLIFY_CI_URL"
  printf '  COOLIFY_TOKEN_B64=<base64 do token, masked>\n'
  [[ -n "$COOLIFY_RESOURCE_UUID" ]] && printf '  COOLIFY_RESOURCE_UUID=%s\n' "$COOLIFY_RESOURCE_UUID"
  [[ -n "$COOLIFY_RESOURCE_TAG" ]] && printf '  COOLIFY_RESOURCE_TAG=%s\n' "$COOLIFY_RESOURCE_TAG"
  exit 0
fi

[[ -n "${GITLAB_PAT:-}" ]] \
  || die "GITLAB_PAT ausente. Gere ci/secrets/lab-secrets.env ou use --no-register."
[[ -n "$GITLAB_API_URL" ]] \
  || die "GITLAB_API_URL/GITLAB_URL ausente em $LAB_SECRETS_FILE"
if [[ -n "$GITLAB_RESOLVE" && "$GITLAB_RESOLVE" != *:*:* ]]; then
  die "--gitlab-resolve deve ter o formato HOST:PORT:ADDR"
fi

curl_args=(--silent --show-error --max-time 30 --header "PRIVATE-TOKEN: $GITLAB_PAT")
if [[ -n "$GITLAB_RESOLVE" ]]; then
  curl_args+=(--resolve "$GITLAB_RESOLVE")
fi

GITLAB_CACERT="${GITLAB_CACERT:-${REPO_ROOT}/ci/ca/rootCA.pem}"
if [[ -f "$GITLAB_CACERT" ]]; then
  curl_args+=(--cacert "$GITLAB_CACERT")
fi

api_url="${GITLAB_API_URL}/api/v4"

if [[ -z "$GITLAB_PROJECT_ID" ]]; then
  [[ -n "${PROJECT_FULL_PATH:-}" ]] \
    || die "defina GITLAB_PROJECT_ID/PROJECT_ID ou PROJECT_FULL_PATH em $LAB_SECRETS_FILE"
  encoded_path="$(printf '%s' "$PROJECT_FULL_PATH" | sed 's|/|%2F|g')"
  log "Descobrindo ID do projeto '$PROJECT_FULL_PATH'..."
  project_json="$(curl "${curl_args[@]}" "${api_url}/projects/${encoded_path}" 2>/dev/null)" \
    || die "falha ao consultar o projeto no GitLab ($GITLAB_API_URL). O DNS/CA estão ok?"
  GITLAB_PROJECT_ID="$(printf '%s' "$project_json" \
    | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  [[ -n "$GITLAB_PROJECT_ID" ]] \
    || { printf '%s\n' "$project_json" >&2; die "não foi possível obter o ID do projeto"; }
fi

upsert_variable() {
  local key="$1" value="$2" masked="$3"
  local tmp_body tmp_file code
  tmp_body="$(mktemp)"
  tmp_file="$(mktemp)"
  printf '%s' "$value" > "$tmp_file"
  chmod 600 "$tmp_body" "$tmp_file"

  code="$(curl "${curl_args[@]}" \
    --output /dev/null --write-out '%{http_code}' \
    "${api_url}/projects/${GITLAB_PROJECT_ID}/variables/${key}" 2>/dev/null || true)"

  case "$code" in
    200)
      code="$(curl "${curl_args[@]}" \
        --request PUT \
        --output "$tmp_body" --write-out '%{http_code}' \
        --data-urlencode "value@${tmp_file}" \
        --data-urlencode "masked=${masked}" \
        --data-urlencode "protected=${GITLAB_VARIABLE_PROTECTED}" \
        "${api_url}/projects/${GITLAB_PROJECT_ID}/variables/${key}" 2>/dev/null || true)"
      ;;
    404)
      code="$(curl "${curl_args[@]}" \
        --request POST \
        --output "$tmp_body" --write-out '%{http_code}' \
        --data-urlencode "key=${key}" \
        --data-urlencode "value@${tmp_file}" \
        --data-urlencode "masked=${masked}" \
        --data-urlencode "protected=${GITLAB_VARIABLE_PROTECTED}" \
        --data-urlencode "variable_type=env_var" \
        "${api_url}/projects/${GITLAB_PROJECT_ID}/variables" 2>/dev/null || true)"
      ;;
    401|403)
      cat "$tmp_body" >&2; rm -f "$tmp_body" "$tmp_file"
      die "PAT sem permissão para variáveis do projeto (HTTP $code)."
      ;;
    *)
      cat "$tmp_body" >&2; rm -f "$tmp_body" "$tmp_file"
      die "falha ao consultar a variável $key (HTTP $code)."
      ;;
  esac

  if [[ "$code" != 200 && "$code" != 201 ]]; then
    cat "$tmp_body" >&2
    rm -f "$tmp_body" "$tmp_file"
    die "GitLab recusou a variável $key (HTTP $code)."
  fi

  rm -f "$tmp_body" "$tmp_file"
  ok "Variável $key registrada (masked=${masked})"
}

log "Registrando variáveis no projeto GitLab ${GITLAB_PROJECT_ID}..."
upsert_variable COOLIFY_URL "$COOLIFY_CI_URL" false

if [[ "$ALLOW_UNMASKED" -eq 1 ]]; then
  warn "registrando COOLIFY_TOKEN sem máscara (--allow-unmasked)."
  upsert_variable COOLIFY_TOKEN "$token" false
  # Mantém a B64 atualizada (sem máscara) para o pipeline não usar valor antigo.
  upsert_variable COOLIFY_TOKEN_B64 "$token_b64" false
else
  # GitLab não aceita "|" em variável mascarada; base64 resolve isso.
  upsert_variable COOLIFY_TOKEN_B64 "$token_b64" true
fi

if [[ -n "$COOLIFY_RESOURCE_UUID" ]]; then
  upsert_variable COOLIFY_RESOURCE_UUID "$COOLIFY_RESOURCE_UUID" false
fi
if [[ -n "$COOLIFY_RESOURCE_TAG" ]]; then
  upsert_variable COOLIFY_RESOURCE_TAG "$COOLIFY_RESOURCE_TAG" false
fi

# ---------------------------------------------------------------------------
# Resumo.
# ---------------------------------------------------------------------------
printf '\n'
ok "Pronto. Token salvo em $ENV_FILE (0600)."
printf '   Variável de CI/CD: %s\n' \
  "$([[ "$ALLOW_UNMASKED" -eq 1 ]] && echo 'COOLIFY_TOKEN (sem máscara)' || echo 'COOLIFY_TOKEN_B64 (mascarada)')"
if [[ -z "$COOLIFY_RESOURCE_UUID" && -z "$COOLIFY_RESOURCE_TAG" ]]; then
  warn "defina COOLIFY_RESOURCE_UUID ou COOLIFY_RESOURCE_TAG para o job de deploy."
  printf '   Ex.: %s/ci/coolify-token.sh --uuid <uuid-da-aplicacao>\n' "$REPO_ROOT"
fi
printf '   O job deploy chamará: POST %s/api/v1/deploy\n' "$COOLIFY_CI_URL"
