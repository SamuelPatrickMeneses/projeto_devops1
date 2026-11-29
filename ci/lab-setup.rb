# frozen_string_literal: true
# Executado via: gitlab-rails runner /tmp/lab-setup.rb
#
# Cria usuário, projeto, runner de instância e PAT, e grava os segredos em
# OUTPUT_FILE (.env). Tokens só existem em claro no momento da criação, por
# isso o arquivo é persistido imediatamente após cada token ser gerado.

require 'fileutils'
require 'time'

# ===== Configuração via ENV (com defaults sensatos) =====
LAB_USER_USERNAME  = ENV.fetch('LAB_USER_USERNAME',  'labuser')
LAB_USER_EMAIL     = ENV.fetch('LAB_USER_EMAIL',     'labuser@lab.test')
LAB_USER_NAME      = ENV.fetch('LAB_USER_NAME',      'Lab User')
LAB_USER_PASSWORD  = ENV.fetch('LAB_USER_PASSWORD',  'LabPass123!')

PROJECT_NAME       = ENV.fetch('LAB_PROJECT_NAME',   'lab-project')
PROJECT_PATH       = ENV.fetch('LAB_PROJECT_PATH',   'lab-project')
# O helper do Coolify clona o repositório por HTTP sem credenciais no
# laboratório, então o projeto precisa ser público. Pode ser sobrescrito por
# LAB_PROJECT_VISIBILITY quando houver autenticação configurada.
PROJECT_VISIBILITY = ENV.fetch('LAB_PROJECT_VISIBILITY', 'public')

RUNNER_DESCRIPTION = ENV.fetch('LAB_RUNNER_DESCRIPTION', 'automation-runner')
RUNNER_TAGS        = ENV.fetch('LAB_RUNNER_TAGS', 'local,docker')
                        .split(',').map(&:strip).reject(&:empty?)

PAT_NAME           = ENV.fetch('LAB_PAT_NAME',  'lab-ci-pat')
PAT_DAYS           = ENV.fetch('LAB_PAT_DAYS',  '90').to_i
PAT_SCOPES         = ENV.fetch('LAB_PAT_SCOPES', 'api,read_repository,write_repository,create_runner')
                        .split(',').map(&:strip).reject(&:empty?)

SSH_KEY_TITLE      = ENV.fetch('LAB_SSH_KEY_TITLE', 'lab-setup')

# /etc/gitlab não é gravável pelo usuário do `gitlab-rails runner`; /tmp é.
# O wrapper copia o arquivo para o host e remove a cópia do container.
OUTPUT_FILE        = ENV.fetch('LAB_OUTPUT_FILE', '/tmp/lab-secrets.env')
FORCE_RECREATE     = ENV['LAB_FORCE_RECREATE'] == 'true'

# external_url configurado no omnibus (ex.: https://gitlab.test:8443)
GITLAB_URL         = ENV.fetch('LAB_GITLAB_URL', Gitlab.config.gitlab.url).sub(%r{/+\z}, '')

# URL usada por containers na rede Docker "coolify" (nome do container/alias).
# O host continua usando GITLAB_URL; o runner usa esta URL no registro.
GITLAB_INTERNAL_URL = ENV.fetch('LAB_GITLAB_INTERNAL_URL', 'http://gitlab').sub(%r{/+\z}, '')

# ===== Helpers =====
def log(msg);      $stdout.puts "[lab-setup] #{msg}";       $stdout.flush; end
def warn_lab(msg); $stderr.puts "[lab-setup] WARN: #{msg}"; $stderr.flush; end
def fail_lab(msg); $stderr.puts "[lab-setup] ERROR: #{msg}"; exit 1; end

def read_env_file(path)
  return {} unless File.exist?(path)

  File.readlines(path).each_with_object({}) do |line, acc|
    s = line.strip
    next if s.empty? || s.start_with?('#') || !s.include?('=')

    key, value = s.split('=', 2)
    next if key.nil? || value.nil?

    value = value.strip
    if value.length >= 2 && value.start_with?('"') && value.end_with?('"')
      value = value[1..-2].gsub('\\"', '"').gsub('\\\\', '\\')
    elsif value.length >= 2 && value.start_with?("'") && value.end_with?("'")
      value = value[1..-2].gsub("'\\''", "'")
    end
    acc[key.strip] = value
  end
end

# Sempre aspas simples: evita expansão de $, `, \, aspas e # no `source`.
def env_quote(value)
  "'#{value.to_s.gsub("'") { "'\\''" }}'"
end

def atomic_write(path, content)
  FileUtils.mkdir_p(File.dirname(path))
  tmp = "#{path}.tmp.#{Process.pid}"
  File.write(tmp, content)
  File.chmod(0o600, tmp)
  File.rename(tmp, path)
end

def render_env(project:, runner:, runner_token:, pat_token:)
  <<~ENV
    # ============================================================
    # Gerado por lab-setup.rb em #{Time.now.utc.iso8601}
    # NÃO COMITAR ESTE ARQUIVO
    # ============================================================

    GITLAB_URL=#{env_quote(GITLAB_URL)}
    GITLAB_INTERNAL_URL=#{env_quote(GITLAB_INTERNAL_URL)}

    # ---- Usuário ----
    LAB_USER_USERNAME=#{env_quote(LAB_USER_USERNAME)}
    LAB_USER_EMAIL=#{env_quote(LAB_USER_EMAIL)}
    LAB_USER_PASSWORD=#{env_quote(LAB_USER_PASSWORD)}

    # ---- Projeto ----
    GITLAB_PROJECT_ID=#{project.id}
    PROJECT_FULL_PATH=#{env_quote(project.full_path)}
    PROJECT_HTTP_URL=#{env_quote(project.http_url_to_repo)}
    PROJECT_SSH_URL=#{env_quote(project.ssh_url_to_repo)}

    # ---- Runner (instance) ----
    GITLAB_RUNNER_ID=#{runner.id}
    GITLAB_RUNNER_DESCRIPTION=#{env_quote(RUNNER_DESCRIPTION)}
    GITLAB_RUNNER_TAGS=#{env_quote(RUNNER_TAGS.join(','))}
    GITLAB_RUNNER_TOKEN=#{env_quote(runner_token)}

    # ---- Personal Access Token ----
    GITLAB_PAT=#{env_quote(pat_token)}
  ENV
end

# Persiste imediatamente: se um passo posterior falhar, os tokens já
# capturados não são perdidos (não são recuperáveis do banco em claro).
def persist_env!(project:, runner:, runner_token:, pat_token:)
  atomic_write(OUTPUT_FILE, render_env(
    project: project, runner: runner,
    runner_token: runner_token, pat_token: pat_token
  ))
  log "Segredos gravados em #{OUTPUT_FILE}"
end

# ===== Bootstrap =====
log 'Iniciando setup do laboratório'
admin = User.find_by_username('root') || fail_lab("usuário admin 'root' não encontrado")

# ----- 1. User -----
log "Garantindo usuário '#{LAB_USER_USERNAME}'"
user = User.find_by_username(LAB_USER_USERNAME)

if user.nil?
  # GitLab 19 exige organização e cria o namespace pessoal via service.
  # User.new + save deixa namespace/organization_id em branco.
  result = Users::CreateService.new(
    admin,
    username:              LAB_USER_USERNAME,
    email:                 LAB_USER_EMAIL,
    name:                  LAB_USER_NAME,
    password:              LAB_USER_PASSWORD,
    password_confirmation: LAB_USER_PASSWORD,
    skip_confirmation:     true,
    organization_id:       Organizations::Organization::DEFAULT_ORGANIZATION_ID
  ).execute

  unless result.success?
    fail_lab("falha ao criar usuário: #{result.message}")
  end

  user = result.payload[:user]
  fail_lab('usuário criado sem namespace pessoal') if user.namespace.nil?
  log "Usuário criado (id=#{user.id}, namespace=#{user.namespace.full_path})"
else
  log "Usuário já existe (id=#{user.id})"
end

# ----- 1b. SSH key (push via SSH) -----
def read_ssh_public_key
  inline = ENV['LAB_SSH_PUBLIC_KEY'].to_s.strip
  return inline unless inline.empty?

  path = ENV['LAB_SSH_PUBLIC_KEY_FILE'].to_s
  return nil if path.empty? || !File.exist?(path)

  File.readlines(path).map(&:strip)
      .find { |line| line.match?(/\A(ssh-|ecdsa-|sk-)/) }
end

ssh_key_value = read_ssh_public_key

if ssh_key_value.nil? || ssh_key_value.empty?
  warn_lab 'nenhuma chave SSH informada; o push via SSH exigirá cadastro manual da chave'
else
  # Compara apenas tipo+material (ignora o comentário da chave).
  key_body = ssh_key_value.split(/\s+/).first(2).join(' ')
  existing_key = user.keys.find do |k|
    k.key.to_s.split(/\s+/).first(2).join(' ') == key_body
  end

  if existing_key
    log "Chave SSH já cadastrada para '#{LAB_USER_USERNAME}' (id=#{existing_key.id})"
  else
    key = user.keys.new(
      title: SSH_KEY_TITLE,
      key: ssh_key_value,
      organization_id: user.organization_id ||
        Organizations::Organization::DEFAULT_ORGANIZATION_ID
    )
    if key.save
      log "Chave SSH cadastrada (id=#{key.id})"
    else
      warn_lab "falha ao cadastrar chave SSH: #{key.errors.full_messages.join('; ')}"
    end
  end
end

# ----- 2. Project -----
log "Garantindo projeto '#{PROJECT_PATH}' em '#{user.username}/'"
project = user.namespace.projects.find_by(path: PROJECT_PATH)

if project.nil?
  project = ::Projects::CreateService.new(
    admin,
    name:                   PROJECT_NAME,
    path:                   PROJECT_PATH,
    namespace_id:           user.namespace.id,
    visibility:             PROJECT_VISIBILITY,
    initialize_with_readme: true
  ).execute

  fail_lab("falha ao criar projeto: #{project.errors.full_messages.join('; ')}") unless project.persisted?
  log "Projeto criado: #{project.full_path}"
else
  log "Projeto já existe: #{project.full_path}"
  if project.visibility != PROJECT_VISIBILITY
    unless project.update(visibility: PROJECT_VISIBILITY)
      fail_lab("falha ao ajustar visibilidade: #{project.errors.full_messages.join('; ')}")
    end
    log "Visibilidade do projeto ajustada para '#{PROJECT_VISIBILITY}'"
  end
end

# ----- 3. Runner (instance-level) -----
existing_env = read_env_file(OUTPUT_FILE)
log "Garantindo runner de instância '#{RUNNER_DESCRIPTION}'"

existing_runner = Ci::Runner.find_by(runner_type: :instance_type, description: RUNNER_DESCRIPTION)

if existing_runner && FORCE_RECREATE
  log "LAB_FORCE_RECREATE=true — removendo runner existente (id=#{existing_runner.id})"
  existing_runner.destroy
  existing_runner = nil
end

runner_token = nil

if existing_runner
  log "Runner já existe (id=#{existing_runner.id})"
  runner_token = existing_env['GITLAB_RUNNER_TOKEN']
  if runner_token.nil? || runner_token.empty? || runner_token.start_with?('<')
    begin
      recovered = existing_runner.token
    rescue StandardError => e
      recovered = nil
      warn_lab "não foi possível recuperar o token do runner: #{e.message}"
    end

    if recovered.to_s.empty?
      warn_lab 'Sem token de runner no .env. Para regenerar: LAB_FORCE_RECREATE=true (deleta e recria o runner)'
      runner_token = '<DELETE_RUNNER_AND_RERUN_WITH_LAB_FORCE_RECREATE>'
    else
      runner_token = recovered
      log 'Token do runner recuperado do banco e será persistido no .env'
    end
  else
    log 'Preservando GITLAB_RUNNER_TOKEN do .env'
  end
  runner = existing_runner
else
  runner = Ci::Runner.new(
    runner_type: :instance_type,
    description: RUNNER_DESCRIPTION,
    tag_list:    RUNNER_TAGS,
    active:      true,
    locked:      false
  )
  runner.ensure_token
  runner_token = runner.token
  fail_lab('token do runner vazio após ensure_token') if runner_token.blank?
  fail_lab("falha ao criar runner: #{runner.errors.full_messages.join('; ')}") unless runner.save
  log "Runner criado (id=#{runner.id}) — token: #{runner_token[0..15]}…"
end

# Grava já o token do runner (e o PAT existente, se houver).
persist_env!(project: project, runner: runner,
             runner_token: runner_token,
             pat_token: existing_env['GITLAB_PAT'].presence)

# ----- 4. PAT (API, push HTTPS e criação de runners) -----
log "Garantindo PAT '#{PAT_NAME}' para '#{LAB_USER_USERNAME}'"

pat_token = existing_env['GITLAB_PAT']
if FORCE_RECREATE || pat_token.nil? || pat_token.empty? || !pat_token.start_with?('glpat-')
  log 'Criando PAT novo (revogando anteriores com o mesmo nome)'
  user.personal_access_tokens.where(name: PAT_NAME, revoked: false).find_each do |t|
    log "  Revogando PAT id=#{t.id}"
    t.revoke!
  end

  new_pat = user.personal_access_tokens.new(
    name:       PAT_NAME,
    scopes:     PAT_SCOPES,
    expires_at: PAT_DAYS.days.from_now
  )
  new_pat.ensure_token
  pat_token = new_pat.token
  fail_lab('token do PAT vazio após ensure_token') if pat_token.blank?
  fail_lab("falha ao criar PAT: #{new_pat.errors.full_messages.join('; ')}") unless new_pat.save
  log "PAT criado (id=#{new_pat.id}) — token: #{pat_token[0..15]}…"
else
  log 'Preservando GITLAB_PAT do .env'
end

# ----- 5. Escrever .env final -----
persist_env!(project: project, runner: runner,
             runner_token: runner_token, pat_token: pat_token)
log 'Pronto.'
