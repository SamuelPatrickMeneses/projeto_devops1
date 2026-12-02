# Lab GitLab (CI local)

Bootstrap automatizado do GitLab local: **usuário + projeto + runner de instância + PAT + `.env`**.
Nenhum clique na UI é necessário.

## Pré-requisitos

- Certificados gerados (`./ci/makeca.sh`) em `ci/ca/`.
- Container `gitlab` rodando (`docker compose -f ci/docker-compose.yml up -d`).
- Rede externa `coolify` criada.
- GitLab já inicializado (a UI responde em `https://gitlab.local:8443`).
- `sudo` disponível para configurar DNS/Traefik.

## Certificados

`ci/makeca.sh` assina os domínios base (`gitlab.local`, `coolify.local`, `*.local`, `localhost`),
os nomes fixos da stack do Coolify (`coolify`, `coolify-db`, `coolify-redis`,
`coolify-realtime`, `coolify-proxy`), o container `gitlab` e **todos os containers
conectados à rede `coolify`** (inclusive parados), descobertos via `docker ps`.

```bash
# do root do repositório
./ci/makeca.sh

# adicionar domínios manualmente
EXTRA_DOMAINS="app.local outro.local" ./ci/makeca.sh

# rede com outro nome
COOLIFY_NETWORK=minha-rede ./ci/makeca.sh
```

O certificado e a config do Traefik são copiados para `/data/coolify/proxy/dynamic`
e o `coolify-proxy` é reiniciado.

## DNS local (`*.local`)

O serviço `dnsmasq` resolve `*.local` para `127.0.0.1` (onde Traefik/GitLab
publicam as portas) e encaminha o restante para `1.1.1.1`/`8.8.8.8`.
Ele escuta **apenas** em `127.0.0.1:53`, sem conflitar com o stub do
systemd-resolved (`127.0.0.53:53`).

```bash
# do root do repositório
docker compose -f ci/docker-compose.yml up -d dnsmasq
./ci/dns-local_registre.sh

resolvectl query gitlab.local
dig +short @127.0.0.1 app.local
```

O script descobre a interface do bridge do Docker (`br-<12 chars do ID da rede>`)
e configura o domínio `~local` no systemd-resolved. Usar o nome `coolify`
diretamente não funciona porque ele é o nome da rede, não da interface.

Se o roteamento por link não funcionar na sua versão do systemd, use um
drop-in global (e reinicie o resolved):

```bash
sudo mkdir -p /etc/systemd/resolved.conf.d
sudo tee /etc/systemd/resolved.conf.d/lab-local.conf >/dev/null <<'EOF'
[Resolve]
DNS=127.0.0.1
Domains=~local
EOF
sudo systemctl restart systemd-resolved
```

## Subida completa

Na raiz do repositório, o wrapper `lab-up.sh` executa as etapas na ordem
correta: rede Docker, stack/proxy do Coolify, certificados, GitLab/DNS, setup
do lab, runner, admin/token/servidor local/app do Coolify e DNS do host.

```bash
./lab-up.sh
./lab-up.sh --uuid <uuid-da-aplicacao>
./lab-up.sh --force
./lab-up.sh --push
./lab-up.sh --trigger-pipeline
```

Opções úteis:

```bash
./lab-up.sh --skip-certs      # não gera certificados
./lab-up.sh --skip-dns        # não altera o DNS do host
./lab-up.sh --skip-runner     # não configura o runner
./lab-up.sh --skip-coolify    # não inicia stack/admin/token/servidor/app do Coolify
./lab-up.sh --push            # envia a main local para o remote GitLab
./lab-up.sh --trigger-pipeline # envia a main e dispara a pipeline
./lab-up.sh --no-push         # dispara a pipeline sem enviar código
```

O wrapper usa o `GITLAB_INTERNAL_URL` para o registro do runner (nome do
container na rede `coolify`) e mantém o `GITLAB_URL` externo para o host.

## Uso

Todos os comandos abaixo partem da raiz do repositório.

```bash
./ci/run-lab-setup.sh
# saída: ci/secrets/lab-secrets.env (chmod 600, ignorado pelo git)
```

Saída customizada e/ou recriação forçada de runner/PAT:

```bash
./ci/run-lab-setup.sh /caminho/para/secrets --force
# equivalente a LAB_FORCE_RECREATE=true
```

Customização via variáveis `LAB_*` exportadas no host (o wrapper repassa ao container):

```bash
LAB_USER_USERNAME=alice \
LAB_USER_PASSWORD='AlicePass!' \
LAB_PROJECT_NAME=meu-app \
LAB_PROJECT_PATH=meu-app \
LAB_RUNNER_TAGS=alice,docker,shell \
./ci/run-lab-setup.sh
```

### Rodando só o script (sem o wrapper)

```bash
docker cp ci/lab-setup.rb gitlab:/tmp/lab-setup.rb
docker exec -e LAB_FORCE_RECREATE=true gitlab gitlab-rails runner /tmp/lab-setup.rb
docker cp gitlab:/tmp/lab-secrets.env ci/secrets/lab-secrets.env
chmod 600 ci/secrets/lab-secrets.env
docker exec gitlab rm -f /tmp/lab-setup.rb /tmp/lab-secrets.env
```

## Variáveis geradas

| Variável | Conteúdo |
|---|---|
| `GITLAB_URL` | `external_url` do omnibus (ex.: `https://gitlab.local:8443`) |
| `GITLAB_INTERNAL_URL` | URL interna usada por containers na rede `coolify` (padrão: `https://gitlab:8443`) |
| `LAB_USER_*` | credenciais do usuário criado |
| `GITLAB_PROJECT_ID` / `PROJECT_FULL_PATH` / `PROJECT_HTTP_URL` / `PROJECT_SSH_URL` | dados do projeto |
| `GITLAB_RUNNER_*` | id, descrição, tags e token (`glrtr-…`) do runner de instância |
| `GITLAB_PAT` | PAT (`glpat-…`) com `api`, `read_repository`, `write_repository`, `create_runner` |

## Usando o `.env`

```bash
source ci/secrets/lab-secrets.env

# clone/push via HTTPS
git clone "https://oauth2:${GITLAB_PAT}@gitlab.local:8443/${PROJECT_FULL_PATH}.git"

# API
curl -sS --header "PRIVATE-TOKEN: $GITLAB_PAT" \
  "$GITLAB_URL/api/v4/projects/$(echo "$PROJECT_FULL_PATH" | sed 's/\//%2F/')/repository/commits" | jq .
```

## Push via SSH

O wrapper registra automaticamente `~/.ssh/id_ed25519.pub` no usuário do lab.
Para usar outro arquivo — ou desabilitar com valor vazio:

```bash
LAB_SSH_KEY_FILE=~/.ssh/minha_chave.pub ./ci/run-lab-setup.sh
LAB_SSH_KEY_FILE= ./ci/run-lab-setup.sh          # não registra chave
```

Depois de garantir o DNS local:

```bash
source ci/secrets/lab-secrets.env

ssh-keyscan -p 2222 gitlab.local >> ~/.ssh/known_hosts
ssh -T -p 2222 git@gitlab.local

# no repositório que será enviado
git remote set-url origin "$PROJECT_SSH_URL"
git push -u origin main
```

`PROJECT_SSH_URL` já inclui `:2222` (mapeamento `2222:22` do compose).
Se ainda não tiver chave: `ssh-keygen -t ed25519 -C "lab@local"` e rode o
setup novamente. Chaves inválidas geram warning, mas não interrompem o setup.

## Registrar o runner

O compose deste diretório não sobe o `gitlab-runner`; o container é criado pelo
script abaixo depois que o token do runner existir:

```bash
./ci/run-lab-setup.sh
./ci/runner-setup.sh
```

O `runner-setup.sh`:

- lê `GITLAB_URL`, `GITLAB_INTERNAL_URL` e `GITLAB_RUNNER_TOKEN` de
  `ci/secrets/lab-secrets.env`;
- registra o runner com `--executor docker` usando `GITLAB_INTERNAL_URL`
  (`https://gitlab:8443`) quando disponível, pois o registro acontece em um
  container na rede `coolify`;
- mantém `GITLAB_URL` (`https://gitlab.local:8443`) para uso no host;
- usa a rede `coolify`, o socket do Docker e o CA local;
- monta o diretório de builds **no mesmo caminho** no host e no container;
- cria/atualiza o container `gitlab-runner` de forma idempotente.

O stage `test` usa Docker Compose dentro do job. Por isso, o Runner precisa do
socket do Docker e de um diretório de builds montado no mesmo caminho no host e
nos containers de job:

```bash
# opcional: caminhos customizados
RUNNER_BUILDS="$HOME/gitlab-runner/builds" ./ci/runner-setup.sh
```

Se o token mudou, o container foi criado com mounts errados ou o runner ainda
usa a URL externa (`gitlab.local`) em vez da interna (`gitlab`):

```bash
./ci/runner-setup.sh --force
```

Observações:

- `--docker-network-mode coolify` garante que os containers de job resolvam
  `gitlab.local`, `coolify` e os demais nomes da rede.
- O par `--builds-dir` + `--docker-volumes` é obrigatório para o stage `test`:
  o Compose inicia containers irmãos via socket do host, e os bind mounts
  relativos do repositório precisam existir no host no mesmo caminho visto
  pelo job.
- O CA é montado em `/etc/gitlab-runner/certs/ca.crt`; o entrypoint oficial
  atualiza o trust store do próprio container do runner.
- Para o clone HTTPS dentro dos jobs, injete o CA (`CI_SERVER_TLS_CA_FILE`) ou defina
  `GIT_SSL_NO_VERIFY=true` como variável de CI/CD.
- Se o runner já existe e o `.env` foi perdido, o setup tenta recuperar o
  token do banco do GitLab. Se isso não for possível, use
  `./ci/run-lab-setup.sh --force` (destrói e recria o runner) e depois
  `./ci/runner-setup.sh --force`.
- Logs: `docker logs -f gitlab-runner`.

## Pipeline: build → test → deploy

O arquivo `.gitlab-ci.yml` define os três stages:

| Stage | O que faz |
|---|---|
| `build` | `./gradlew :app:war` em `gradle:8.7-jdk17`; publica `app/build/libs/*.war` como artefato. |
| `test` | Sobe o profile `test` do `docker-compose.yml` via socket do Docker; executa `:app:test` no container `java-test` e derruba a stack no final. |
| `deploy` | Só na branch padrão: faz `POST $COOLIFY_URL/api/v1/deploy` com Bearer token para o UUID/tag configurado. |

O stage `test` usa `ci/docker-compose.ci.yml`, que remove a publicação das
portas `80` (nginx-dev) e `4444` (selenium) para não conflitar com o proxy do
Coolify. Os testes rodam na rede interna do Compose; não dependem dessas portas
no host. O override usa `!reset`, suportado pelo Compose v2.24+ (o
`docker:29-cli` do job já traz v5.x).

O Runner executa o job de deploy; **o Runner não acessa o Coolify diretamente**.
Quem faz a chamada é o `curl` do job, autenticado com o token.

### Coolify: primeiro admin

O primeiro admin não precisa ser criado pela UI. O script usa Tinker, reinicia
o container `coolify`, aguarda o healthcheck e cria o usuário `id=0` como
`owner` da Root Team:

```bash
# do root do repositório
./ci/coolify-create-admin.sh

# credenciais em ci/secrets/coolify-admin.env (0600)
```

Para definir email/senha:

```bash
COOLIFY_ADMIN_EMAIL=admin@lab.local \
COOLIFY_ADMIN_PASSWORD='MinhaSenhaForte!' \
./ci/coolify-create-admin.sh
```

O script é idempotente: se já existir um admin, ele não sobrescreve nada. Use
`--force` para redefinir senha/email/nome do usuário `id=0` existente e
`--show-password` para exibir a senha gerada no terminal (evite em logs).

### Coolify: token automático

Pré-requisito: o primeiro admin do Coolify precisa existir. Rode
`./ci/coolify-create-admin.sh` uma vez. Depois:

```bash
# do root do repositório
./ci/coolify-token.sh --uuid <uuid-da-aplicacao>
# ou, se preferir agrupar recursos por tag:
./ci/coolify-token.sh --tag production
```

O script usa `GITLAB_URL` (host/DNS) por padrão. Para registrar usando o nome
do container sem depender do DNS do host, informe a URL interna e um
`--resolve` para o loopback:

```bash
./ci/coolify-token.sh \
  --gitlab-url https://gitlab:8443 \
  --gitlab-resolve gitlab:8443:127.0.0.1 \
  --uuid <uuid-da-aplicacao>
```

O script:

1. habilita **API Access** no Coolify (`instance_settings.is_api_enabled`);
2. cria um token com as abilities `read,write,deploy` via `php artisan tinker`
   (não existe um comando `coolify:create-token` no Coolify 4.x);
3. grava `ci/secrets/coolify.env` com permissão `0600` **antes** de validar;
4. valida o token em `GET /api/v1/version`;
5. registra as variáveis no projeto do GitLab usando o PAT de
   `ci/secrets/lab-secrets.env`.

O token padrão inclui `write` para permitir criação de ambientes, projetos e
outros recursos via API. Para um token de deploy com o mínimo necessário, use
`--abilities read,deploy`. Para adicionar `write` a uma lista existente, use
`--write`:

```bash
# token de provisionamento (padrão, com escrita)
./ci/coolify-token.sh --uuid <uuid>

# token restrito, apenas leitura e deploy
./ci/coolify-token.sh --force --abilities read,deploy --uuid <uuid>

# lista explícita
./ci/coolify-token.sh --force --abilities read,write,deploy --uuid <uuid>
```

Sem `--force`, um `COOLIFY_TOKEN` já existente no `coolify.env` é reutilizado
(o valor em claro não é recuperável depois) e as abilities **não são alteradas**.
Use `--force` para revogar/criar outro token com o mesmo nome. Se o GitLab
estiver parado, use `--no-register` para trocar o token agora e, depois, rode o
script sem `--force` para registrar as variáveis no projeto:

```bash
./ci/coolify-token.sh --force --no-register --uuid <uuid>
# ... GitLab no ar ...
./ci/coolify-token.sh --uuid <uuid>
```

Se o GitLab ainda não estiver pronto, use `--no-register`; depois rode o script
novamente (sem `--force`) para registrar as variáveis:

```bash
./ci/coolify-token.sh --no-register --uuid <uuid>
# ... GitLab no ar ...
./ci/coolify-token.sh --uuid <uuid>
```

Para descobrir o UUID de uma aplicação já criada no Coolify:

```bash
source ci/secrets/coolify.env
curl -sS -H "Authorization: Bearer $COOLIFY_TOKEN" \
  http://127.0.0.1:8000/api/v1/applications | jq '.[] | {uuid, name}'
```

### Variáveis de CI/CD registradas

| Variável | Mascarada | Conteúdo |
|---|---|---|
| `COOLIFY_URL` | não | URL usada pelos jobs; padrão `http://coolify:8080` (rede Docker), não `https://coolify.local`. |
| `COOLIFY_TOKEN_B64` | sim | Token do Coolify em base64. O job de deploy decodifica para `COOLIFY_TOKEN`. |
| `COOLIFY_RESOURCE_UUID` | não | UUID da aplicação/recurso que o deploy deve acionar. |
| `COOLIFY_RESOURCE_TAG` | não | Alternativa ao UUID: tag de recursos do Coolify. |

O token do Coolify tem o formato `<id>|<hash>`. O GitLab **não aceita `|` em
variável mascarada**, por isso o script registra `COOLIFY_TOKEN_B64` (base64,
mascarada) e o pipeline decodifica em tempo de execução. Se a instância do
GitLab recusar até o base64, use `--allow-unmasked` ciente de que o valor
ficará visível nos logs em caso de vazamento. O arquivo local
`ci/secrets/coolify.env` continua com o token em claro e permissão `0600`.

O padrão `COOLIFY_URL=http://coolify:8080` evita depender de TLS/mkcert:
os containers de job estão na rede `coolify`, então `coolify` resolve para o
container e a porta 8080 não exige CA. Se você configurou o domínio
`https://coolify.local` no proxy do Coolify, use:

```bash
./ci/coolify-token.sh \
  --url https://coolify.local \
  --host-url https://coolify.local
```

Nesse caso, crie a variável de CI/CD `MKCERT_ROOT_CA` do tipo **File** com o
conteúdo de `ci/ca/rootCA.pem`; o job exporta `CURL_CA_BUNDLE` para o `curl`.

O deploy só roda na branch padrão (`$CI_DEFAULT_BRANCH`). A aplicação precisa
existir no Coolify; o pipeline apenas dispara o deploy do recurso configurado.

### URL do GitLab usada pelo Coolify

O Coolify está na rede Docker `coolify`, então a aplicação deve clonar o
repositório pelo nome do container, não pelo domínio do host:

```text
SSH:   ssh://git@gitlab:22/labuser/lab-project.git
HTTPS: https://gitlab:8443/labuser/lab-project.git
```

No host, continue usando `https://gitlab.local:8443` e
`ssh://git@gitlab.local:2222/...`. Para HTTPS interno, o container que faz o
clone precisa confiar em `ci/ca/rootCA.pem`; para SSH, use uma deploy key com
acesso de leitura ao projeto.

## Segurança

- `ci/secrets/`, `ci/gitlab/`, `ci/gitlab-runner/` e as chaves privadas de `ci/ca/` estão no `.gitignore`.
- `ci/gitlab-runner/config/config.toml` contém o token de autenticação do runner; mantenha o diretório fora do git.
- `lab-secrets.env`, `coolify.env` e `coolify-admin.env` são escritos com permissão `0600` e de forma atômica.
- Os tokens são gravados imediatamente após a criação: se um passo posterior falhar,
  não é preciso recriar o runner nem o token do Coolify.
- O stage `test` monta `/var/run/docker.sock` no container de job. Isso dá ao job
  controle efetivo do daemon Docker do host; use apenas neste laboratório, não em
  um Runner compartilhado ou exposto.
- O token do Coolify é registrado no GitLab como `COOLIFY_TOKEN_B64` mascarada.
  Evite `--allow-unmasked` fora do laboratório.
