# Notes App

Aplicação de notas com frontend estático empacotado no WAR, API REST em Jakarta EE (OpenLiberty) e banco PostgreSQL, orquestrada com Docker Compose. Em produção o próprio Open Liberty serve o frontend e a API; nos profiles de desenvolvimento/teste o `nginx-dev` atua como servidor estático e proxy reverso.

## Rotas

```
Open Liberty (java) :8080
 ├── / → frontend estático empacotado no WAR (origem: ./frontend)
 │   ├── /              listagem de notas
 │   ├── /new.html      criar nota
 │   ├── /update.html   editar nota (?id=)
 │   └── /show.html     visualizar nota (?id=)
 │
 └── /api/* → JAX-RS (ApplicationPath "/api")
     └── /api/notes
         ├── GET    → findAll()       200
         ├── GET    /{id} → findById()  200 / 204
         ├── POST   → create()          201 / 400
         ├── PUT    /{id} → update()    201 / 400
         └── DELETE /{id} → delete()    204
```

> Em produção/Coolify não existe nginx: o WAR responde por `/` e `/api/*`.
> Nos profiles `dev` e `test`, o `nginx-dev` continua na frente do `java-dev`.

## Dependências

### Jakarta EE 10 (OpenLiberty)

| Feature               | Função                                   |
|-----------------------|------------------------------------------|
| `servlet-5.0`        | Servlet container                        |
| `restfulWs-3.0`      | REST endpoints (JAX-RS)                  |
| `persistence-3.0`    | JPA / EclipseLink                        |
| `beanValidation-3.0` | Validação de beans (`@Size`)             |
| `jdbc-4.2`           | Conexão com PostgreSQL                   |
| `jsonb-2.0`          | Serialização JSON                        |

### Testes (Gradle)

| Dependência                          | Uso                                    |
|--------------------------------------|----------------------------------------|
| `junit-jupiter`                     | Framework de testes                    |
| `jersey-client` + `jersey-hk2` + `jersey-media-jsonbinding` | Cliente HTTP JAX-RS |
| `selenium-java`                     | Automação de navegador                 |

### Banco

PostgreSQL com schema gerado automaticamente pelo JPA.

---

## Testes

### NoteControllerTest — Integração da API

Ordem fixa, compartilha `createdNoteId` via static:

| Ordem | Teste                | Descrição                                  |
|-------|----------------------|--------------------------------------------|
| 1     | `testCreate`         | POST `/api/notes` → 201                    |
| 2     | `testGetAll`         | GET `/api/notes` → 200 + lista não vazia   |
| 3     | `testGetOne`         | GET `/api/notes/{id}` → 200                |
| 4     | `testUpdate`         | PUT `/api/notes/{id}` → 201                |
| 5     | `testDelete`         | DELETE `/api/notes/{id}` → 204             |
| 6     | `testGetOne_NotFound` | GET `/api/notes/{id}` → 204 (já deletada) |

URL base: `base.uri` (padrão `http://nginx-dev/api`). Os testes usam o profile `test`, que ainda sobe o `nginx-dev`; o WAR com frontend empacotado é o caminho usado em produção.

### NoteAcceptanceTest — Aceitação (Selenium)

`@TestInstance(PER_CLASS)`. Conecta ao Selenium Grid, usa `HttpClient` para limpeza de dados via API.
Os testes interagem com JavaScript real no browser — carregamento assíncrono, redirecionamentos via `open()`
e branches condicionais (ex.: ID inválido) são todos exercitados.

**Isolamento:** `@BeforeEach` deleta todas as notas via GET + DELETE; `@AfterEach` deleta a nota criada no teste.

**Listagem (`/`)**

| Teste                                    | Descrição                                                        |
|------------------------------------------|------------------------------------------------------------------|
| `testListPage_showsEmptyState`           | "Sem notas." quando não há notas; link "Criar nota" visível       |
| `testListPage_showsExistingNotes`        | Cria nota via API, verifica título (link p/ show), Editar e Deletar |

**Detalhes (`/show.html?id=`)**

| Teste                                         | Descrição                                                           |
|-----------------------------------------------|---------------------------------------------------------------------|
| `testShowPage_displaysExistingNoteData`       | Título e conteúdo carregados via fetch; botões Editar/Deletar visíveis |
| `testShowPage_deleteNote_redirectsToIndex`    | Deleta via show page, redireciona para `/`, nota some da lista       |
| `testShowPage_updateButton_navigatesToUpdatePage` | Botão Editar navega para update.html com ID; dados pré-carregados |
| `testShowPage_invalidId_redirectsToIndex`     | ID não numérico redireciona imediatamente para `/`                   |

**Criação (`/new.html`)**

| Teste                                    | Descrição                                                              |
|------------------------------------------|------------------------------------------------------------------------|
| `testCreateNote_createsAndRedirectsToList` | Preenche formulário, salva, verifica redirect e título na lista       |

**Edição (`/update.html?id=`)**

| Teste                                    | Descrição                                                          |
|------------------------------------------|--------------------------------------------------------------------|
| `testUpdatePage_loadsExistingData`       | Dados pré-carregados no formulário; botões Update/Delete presentes |
| `testUpdateNote_updatesAndRedirectsToList` | Edita, salva, verifica redirect e título atualizado na lista      |

| Propriedade    | Padrão                        | Descrição                   |
|----------------|-------------------------------|-----------------------------|
| `selenium.hub` | `http://selenium-chrome:4444/wd/hub` | Selenium Grid       |
| `app.url`      | `http://nginx-dev`            | URL base da aplicação       |
| `api.base`     | `{app.url}/api`               | URL base da API REST        |

---

## Como Rodar

### Testes (comando único)

Sobe toda infraestrutura (db → java-dev → nginx-dev → selenium-chrome), executa os testes e encerra:

```bash
docker compose --profile test up --abort-on-container-exit --exit-code-from java-test
docker compose --profile test down
```

### Desenvolvimento

```bash
docker compose --profile dev up -d
```

Acessar `http://localhost`.

### Produção

O profile `prod` usa `db-prod`, compila o WAR no `java-build` (incluindo o frontend) e inicia o Open Liberty. Não há nginx nesse profile.

```bash
cp example.prod-template.env .env
docker compose --profile prod up -d --build
```

O serviço `java` não publica porta no host; ele escuta em `8080` na rede interna. Para validar localmente:

```bash
docker compose --profile prod exec java \
  curl -fsS http://localhost:8080/api/notes
```

No laboratório, o acesso externo é feito pelo proxy do Coolify:

```text
https://todo.test/          → frontend
https://todo.test/api/notes → API
```

## CI/CD local (GitLab + Runner + Coolify)

O laboratório completo é orquestrado pelo script na raiz:

```bash
./lab-up.sh
```

Ele executa, nesta ordem: rede Docker, verificação/início do stack/proxy do
Coolify, certificados, GitLab/DNS, setup do lab (usuário, projeto, runner e PAT),
configuração do GitLab Runner, criação do admin/token/servidor local/app e DNS
do host. Para pular etapas ou informar o alvo de deploy:

```bash
./lab-up.sh --uuid <uuid-da-aplicacao>
./lab-up.sh --skip-certs --skip-dns
./lab-up.sh --push
./lab-up.sh --trigger-pipeline
```

O `--trigger-pipeline` envia a `main` local para o remote GitLab antes de
disparar a pipeline. Use `--no-push` para disparar a pipeline sem enviar código.

O projeto do laboratório é criado como público (`LAB_PROJECT_VISIBILITY=public`)
porque o helper do Coolify clona via HTTP sem credenciais. Para usar um
repositório privado, configure autenticação no Coolify e sobrescreva essa
variável.

Detalhes de configuração, pipeline e solução de problemas: [`ci/README.md`](ci/README.md).
