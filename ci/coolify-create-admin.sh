#!/usr/bin/env bash
# Cria o primeiro admin do Coolify via Tinker, de forma idempotente.
#
# O primeiro usuário do Coolify é especial: precisa ter id=0 e ser owner da
# Root Team (teams.id=0). O script reinicia o container para deixar a aplicação
# em estado limpo antes da criação e grava as credenciais em
# ci/secrets/coolify-admin.env (0600).
#
# Uso:
#   ./ci/coolify-create-admin.sh [opções]
#
# Opções:
#   --email EMAIL           Email do admin (padrão: admin@coolify.local)
#   --password SENHA        Senha do admin (padrão: gera uma senha aleatória)
#   --name NOME             Nome exibido (padrão: Coolify Admin)
#   --env ARQUIVO           Arquivo de saída (padrão: ci/secrets/coolify-admin.env)
#   --no-env                Não carrega o arquivo de credenciais existente
#   --no-restart            Não reinicia o container antes de criar o admin
#   --force                 Atualiza o admin id=0 existente (senha/email/nome)
#   --show-password         Mostra a senha no terminal (cuidado com logs)
#   --wait-timeout SEGUNDOS Tempo máximo aguardando o healthcheck (padrão: 120)
#   -h, --help              Esta ajuda
#
# Exemplos:
#   ./ci/coolify-create-admin.sh
#   COOLIFY_ADMIN_EMAIL=admin@lab.local ./ci/coolify-create-admin.sh
#   ./ci/coolify-create-admin.sh --force --password 'MinhaSenha!'
#
# Pré-requisitos:
#   - Container "coolify" existente.
#   - Docker e openssl disponíveis (openssl só é necessário para gerar senha).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_ENV_FILE="${SCRIPT_DIR}/secrets/coolify-admin.env"
ENV_FILE=""
LOAD_ENV=1
RESTART=1
FORCE=0
SHOW_PASSWORD=0

COOLIFY_CONTAINER="${COOLIFY_CONTAINER:-coolify}"
COOLIFY_ADMIN_NAME="${COOLIFY_ADMIN_NAME:-Coolify Admin}"
COOLIFY_ADMIN_EMAIL="${COOLIFY_ADMIN_EMAIL:-}"
COOLIFY_ADMIN_PASSWORD="${COOLIFY_ADMIN_PASSWORD:-}"
COOLIFY_WAIT_TIMEOUT="${COOLIFY_WAIT_TIMEOUT:-120}"

log()  { printf '▶ %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Cria o primeiro admin do Coolify via Tinker, de forma idempotente.

Uso:
  ./ci/coolify-create-admin.sh [opções]

Opções:
  --email EMAIL           Email do admin (padrão: admin@coolify.local)
  --password SENHA        Senha do admin (padrão: gera uma senha aleatória)
  --name NOME             Nome exibido (padrão: Coolify Admin)
  --env ARQUIVO           Arquivo de saída (padrão: ci/secrets/coolify-admin.env)
  --no-env                Não carrega o arquivo de credenciais existente
  --no-restart            Não reinicia o container antes de criar o admin
  --force                 Atualiza o admin id=0 existente (senha/email/nome)
  --show-password         Mostra a senha no terminal (cuidado com logs)
  --wait-timeout SEGUNDOS Tempo máximo aguardando o healthcheck (padrão: 120)
  -h, --help              Esta ajuda

O script reinicia o container "coolify" antes de criar o usuário e aguarda o
healthcheck ficar saudável. Se já existir um admin, ele não sobrescreve nada,
a menos que --force seja usado.
EOF
}

# ---------------------------------------------------------------------------
# Carrega o arquivo de credenciais antes de aplicar os argumentos.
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

if [[ "$LOAD_ENV" -eq 1 ]]; then
  load_env "$ENV_FILE"
fi

# ---------------------------------------------------------------------------
# Argumentos (sobrescrevem o arquivo e o ambiente).
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --email)
      [[ $# -ge 2 ]] || die "--email exige um valor"
      COOLIFY_ADMIN_EMAIL="$2"; shift
      ;;
    --email=*) COOLIFY_ADMIN_EMAIL="${1#--email=}" ;;
    --password)
      [[ $# -ge 2 ]] || die "--password exige um valor"
      COOLIFY_ADMIN_PASSWORD="$2"; shift
      ;;
    --password=*) COOLIFY_ADMIN_PASSWORD="${1#--password=}" ;;
    --name)
      [[ $# -ge 2 ]] || die "--name exige um valor"
      COOLIFY_ADMIN_NAME="$2"; shift
      ;;
    --name=*) COOLIFY_ADMIN_NAME="${1#--name=}" ;;
    --env)
      [[ $# -ge 2 ]] || die "--env exige um caminho"
      ENV_FILE="$2"; shift
      ;;
    --env=*) ENV_FILE="${1#--env=}" ;;
    --no-env) LOAD_ENV=0 ;;
    --no-restart) RESTART=0 ;;
    --force) FORCE=1 ;;
    --show-password) SHOW_PASSWORD=1 ;;
    --wait-timeout)
      [[ $# -ge 2 ]] || die "--wait-timeout exige um valor"
      COOLIFY_WAIT_TIMEOUT="$2"; shift
      ;;
    --wait-timeout=*) COOLIFY_WAIT_TIMEOUT="${1#--wait-timeout=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

COOLIFY_ADMIN_NAME="${COOLIFY_ADMIN_NAME:-Coolify Admin}"
COOLIFY_ADMIN_EMAIL="${COOLIFY_ADMIN_EMAIL:-admin@coolify.local}"

[[ "$COOLIFY_WAIT_TIMEOUT" =~ ^[0-9]+$ ]] \
  || die "--wait-timeout deve ser um número inteiro"
[[ "$COOLIFY_ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] \
  || die "email inválido: $COOLIFY_ADMIN_EMAIL"

# ---------------------------------------------------------------------------
# Pré-requisitos.
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker não encontrado"
docker inspect "$COOLIFY_CONTAINER" >/dev/null 2>&1 \
  || die "container '$COOLIFY_CONTAINER' não existe"

docker inspect -f '{{.State.Running}}' "$COOLIFY_CONTAINER" 2>/dev/null | grep -qx true \
  || die "container '$COOLIFY_CONTAINER' não está rodando"

tinker() {
  docker exec "$COOLIFY_CONTAINER" php artisan tinker --execute="$1"
}

get_user_count() {
  local raw count
  raw="$(tinker 'echo "COUNT=".\App\Models\User::count();' 2>/dev/null || true)"
  count="$(printf '%s\n' "$raw" | sed -n 's/^COUNT=//p' | tail -n 1 | tr -cd '0-9')"
  [[ -n "$count" ]] || die "não foi possível consultar usuários do Coolify"
  printf '%s' "$count"
}

get_root_user_id() {
  local raw value
  raw="$(tinker 'echo "ROOT=".(\App\Models\User::find(0) ? "1" : "0");' 2>/dev/null || true)"
  value="$(printf '%s\n' "$raw" | sed -n 's/^ROOT=//p' | tail -n 1 | tr -cd '01')"
  [[ -n "$value" ]] || die "não foi possível consultar o usuário id=0 do Coolify"
  printf '%s' "$value"
}

verify_root_admin() {
  local raw
  raw="$(docker exec \
    -e "COOLIFY_ADMIN_EMAIL=${COOLIFY_ADMIN_EMAIL}" \
    "$COOLIFY_CONTAINER" php artisan tinker --execute='
$email = getenv("COOLIFY_ADMIN_EMAIL");
$user = \App\Models\User::find(0);
if (! $user) { echo "VERIFY=NO_USER\n"; exit(0); }
$isRootOwner = $user->teams()
    ->where("teams.id", 0)
    ->wherePivot("role", "owner")
    ->exists();
$emailOk = $email === false || $email === "" || $user->email === $email;
echo "VERIFY=".($isRootOwner && $emailOk ? "OK" : "NOT_ROOT_OWNER")."\n";
echo "EMAIL=".$user->email."\n";
' 2>/dev/null || true)"
  printf '%s\n' "$raw"
}

wait_for_coolify() {
  local deadline=$((SECONDS + COOLIFY_WAIT_TIMEOUT))
  local status health
  while ((SECONDS < deadline)); do
    status="$(docker inspect -f '{{.State.Status}}' "$COOLIFY_CONTAINER" 2>/dev/null || true)"
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$COOLIFY_CONTAINER" 2>/dev/null || true)"
    if [[ "$status" == "running" && ( "$health" == "healthy" || "$health" == "none" ) ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

write_kv() {
  local key="$1" value="$2"
  [[ "$value" != *"'"* ]] || die "valor de $key contém aspas simples"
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
    printf '# Gerado por ci/coolify-create-admin.sh em %s\n' "$(date -u +%FT%TZ)"
    printf '# NÃO COMITAR: ci/secrets/ está no .gitignore\n\n'
    write_kv COOLIFY_ADMIN_NAME "$COOLIFY_ADMIN_NAME"
    write_kv COOLIFY_ADMIN_EMAIL "$COOLIFY_ADMIN_EMAIL"
    write_kv COOLIFY_ADMIN_PASSWORD "$COOLIFY_ADMIN_PASSWORD"
    write_kv COOLIFY_ADMIN_USER_ID 0
    write_kv COOLIFY_ADMIN_TEAM_ID 0
  } > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

generate_password() {
  command -v openssl >/dev/null 2>&1 || die "openssl não encontrado para gerar a senha"
  COOLIFY_ADMIN_PASSWORD="$(openssl rand -hex 24)"
  log "Senha aleatória gerada (48 caracteres hex)."
}

validate_credentials() {
  [[ "$COOLIFY_ADMIN_PASSWORD" != *"'"* ]] \
    || die "a senha não pode conter aspas simples (limitação do arquivo .env)"
  [[ "$COOLIFY_ADMIN_PASSWORD" != *$'\n'* ]] \
    || die "a senha não pode conter quebra de linha"
  [[ "$COOLIFY_ADMIN_EMAIL" != *"'"* ]] \
    || die "o email não pode conter aspas simples"
  [[ "$COOLIFY_ADMIN_NAME" != *"'"* ]] \
    || die "o nome não pode conter aspas simples"
}

# ---------------------------------------------------------------------------
# Tinker: cria ou atualiza o admin id=0.
# ---------------------------------------------------------------------------
run_admin_save() {
  local mode="$1"
  local php_code create_out
  php_code=$(cat <<'PHP'
$mode = getenv('COOLIFY_ADMIN_MODE') ?: 'create';
$email = getenv('COOLIFY_ADMIN_EMAIL');
$password = getenv('COOLIFY_ADMIN_PASSWORD');
$name = getenv('COOLIFY_ADMIN_NAME') ?: 'Coolify Admin';

if ($email === false || $email === '' || $password === false || $password === '') {
    fwrite(STDERR, "MISSING_CREDENTIALS\n");
    exit(1);
}

$team = \App\Models\Team::find(0);
if (! $team) {
    fwrite(STDERR, "NO_ROOT_TEAM\n");
    exit(3);
}

$user = \App\Models\User::find(0);
if ($mode === 'create') {
    if (\App\Models\User::query()->exists()) {
        fwrite(STDERR, "USER_ALREADY_EXISTS\n");
        exit(2);
    }
    if ($user) {
        fwrite(STDERR, "ROOT_USER_ALREADY_EXISTS\n");
        exit(2);
    }
    $user = (new \App\Models\User)->forceFill([
        'id' => 0,
        'name' => $name,
        'email' => $email,
        'password' => \Illuminate\Support\Facades\Hash::make($password),
        'email_verified_at' => now(),
    ]);
    $user->save();
} else {
    if (! $user) {
        fwrite(STDERR, "NO_ROOT_USER\n");
        exit(3);
    }
    $user->forceFill([
        'name' => $name,
        'email' => $email,
        'password' => \Illuminate\Support\Facades\Hash::make($password),
        'email_verified_at' => now(),
    ])->save();
}

if ($user->teams()->where('teams.id', $team->id)->exists()) {
    $user->teams()->updateExistingPivot($team->id, ['role' => 'owner']);
} else {
    $user->teams()->attach($team, ['role' => 'owner']);
}

$user->forceFill(['current_team_id' => $team->id])->save();

$settings = \App\Models\InstanceSettings::first();
if ($settings) {
    $settings->is_registration_enabled = false;
    $settings->save();
}

$verified = \App\Models\User::find(0);
$isRootOwner = $verified && $verified->teams()
    ->where('teams.id', $team->id)
    ->wherePivot('role', 'owner')
    ->exists();

echo "SAVED=".($isRootOwner ? "1" : "0")."\n";
echo "MODE=".$mode."\n";
echo "USER_ID=".($verified ? $verified->id : -1)."\n";
echo "TEAM_ID=".$team->id."\n";
if (! $isRootOwner) {
    fwrite(STDERR, "NOT_ROOT_OWNER\n");
    exit(4);
}
PHP
)

  log "Gravando admin '$COOLIFY_ADMIN_EMAIL' (id=0, Root Team owner, mode=$mode)..."
  if ! create_out="$(docker exec \
    -e "COOLIFY_ADMIN_MODE=${mode}" \
    -e "COOLIFY_ADMIN_EMAIL=${COOLIFY_ADMIN_EMAIL}" \
    -e "COOLIFY_ADMIN_PASSWORD=${COOLIFY_ADMIN_PASSWORD}" \
    -e "COOLIFY_ADMIN_NAME=${COOLIFY_ADMIN_NAME}" \
    "$COOLIFY_CONTAINER" php artisan tinker --execute="$php_code" 2>&1)"; then
    printf '%s\n' "$create_out" >&2
    die "falha ao gravar o admin do Coolify"
  fi

  printf '%s\n' "$create_out" | grep -q '^SAVED=1$' \
    || { printf '%s\n' "$create_out" >&2; die "o Coolify não confirmou a gravação do admin"; }
}

# ---------------------------------------------------------------------------
# Idempotência: se já existe admin, não sobrescreve sem --force.
# ---------------------------------------------------------------------------
user_count="$(get_user_count)"

if [[ "$user_count" -gt 0 && "$FORCE" -eq 0 ]]; then
  verify_out="$(verify_root_admin)"
  verify_status="$(printf '%s\n' "$verify_out" | sed -n 's/^VERIFY=//p' | tail -n 1)"
  existing_email="$(printf '%s\n' "$verify_out" | sed -n 's/^EMAIL=//p' | tail -n 1)"

  if [[ "$verify_status" == "OK" ]]; then
    ok "Admin do Coolify já existe (id=0, email=$existing_email). Nada alterado."
    if [[ "$SHOW_PASSWORD" -eq 1 && -n "$COOLIFY_ADMIN_PASSWORD" ]]; then
      printf '   Senha: %s\n' "$COOLIFY_ADMIN_PASSWORD"
    fi
    exit 0
  fi

  printf '%s\n' "$verify_out" >&2
  die "já existe usuário no Coolify, mas ele não corresponde ao admin esperado (email=$COOLIFY_ADMIN_EMAIL). Use --force para atualizar o id=0."
fi

if [[ "$FORCE" -eq 1 && "$user_count" -gt 0 ]]; then
  [[ "$(get_root_user_id)" == "1" ]] \
    || die "--force só é seguro quando o usuário id=0 existe; encontrado(s) $user_count usuário(s) sem id=0."
  [[ -n "$COOLIFY_ADMIN_PASSWORD" ]] || generate_password
  validate_credentials
  run_admin_save update
else
  # -------------------------------------------------------------------------
  # Criação: gera senha, reinicia o container e recheca a ausência de usuários.
  # -------------------------------------------------------------------------
  [[ -n "$COOLIFY_ADMIN_PASSWORD" ]] || generate_password
  validate_credentials

  if [[ "$RESTART" -eq 1 ]]; then
    log "Reiniciando container '$COOLIFY_CONTAINER'..."
    docker restart "$COOLIFY_CONTAINER" >/dev/null
    log "Aguardando healthcheck (até ${COOLIFY_WAIT_TIMEOUT}s)..."
    wait_for_coolify \
      || die "container '$COOLIFY_CONTAINER' não ficou saudável em ${COOLIFY_WAIT_TIMEOUT}s"
    ok "Container saudável."
  else
    warn "reinício desabilitado (--no-restart)."
  fi

  user_count="$(get_user_count)"
  [[ "$user_count" -eq 0 ]] \
    || die "um usuário apareceu durante o restart; nada foi alterado. Use --force se ele for o admin id=0."

  run_admin_save create
fi

# ---------------------------------------------------------------------------
# Persistência imediata das credenciais (0600).
# ---------------------------------------------------------------------------
write_env
ok "Admin gravado: id=0, email=$COOLIFY_ADMIN_EMAIL"
ok "Credenciais em $ENV_FILE (0600)"
printf '   Login: http://localhost:8000\n'
if [[ "$SHOW_PASSWORD" -eq 1 ]]; then
  printf '   Senha: %s\n' "$COOLIFY_ADMIN_PASSWORD"
else
  printf '   Senha: (ver arquivo; use --show-password para exibir)\n'
fi
