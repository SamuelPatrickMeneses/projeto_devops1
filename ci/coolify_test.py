#!/bin/python3.14 

from click.decorators import R
import uuid
import secrets
import urllib.request as request
import os 
import json
import base64
import sys

import logging

logging.basicConfig(
    level=logging.INFO, format="%(asctime)s - %(levelname)s - Linha: %(lineno)d - %(message)s"
)


HOST = "https://coolify.test"
PROJECT_NAME = 'lab'
ENVIRONMENT = 'production'

def loadEnvFile(name, env_dict = None) :
    with open(name) as f:
        for line in f.readlines():
            #print(f'load line {line}')
            key_value = line.strip().split('=', 1)
            if len( key_value) != 2:
                continue
            [key, value] = key_value
            value = value.strip("'").strip('"')
            if env_dict == None:
                os.environ[key] = value
            else:
                env_dict[key] = value

TOKEN = None
# URL acessível tanto pelo host (via proxy/Traefik) quanto pelo helper
# do Coolify (na rede coolify, o alias gitlab.test aponta para o GitLab).
REPOSITORY_URL =  'http://gitlab.test/labuser/lab-project.git'


def coolify(path, _method = 'GET', _data = None):
    HEADERS = {
        'Authorization': f'Bearer {TOKEN}',
        'Content-Type': 'application/json',
        'Accept': 'application/json' 
    }
    req = None
    url = f"{HOST}/api/v1{path}"
    if _data != None:
        req = request.Request(
            url,
            headers= HEADERS,
            method = _method,
            data = json.dumps(_data).encode("utf-8")
        )
    else:
        req = request.Request(
            url,
            headers = HEADERS,
            method = _method
        )
    try:
        with request.urlopen(req, timeout=30) as response:
            return json.load(response)
    except request.HTTPError as e:
        print(f"Error code: {e.code}\n in route: {_method} {e.url}\n message: {e.msg}\n")
        return None

def gitlabVariable(key, value, masked=False):
    """Cria/atualiza uma variável de CI no GitLab sem derrubar o teste."""
    base = os.getenv('GITLAB_URL')
    token = os.getenv('GITLAB_PAT')
    project = os.getenv('GITLAB_PROJECT_ID')
    if not all([base, token, project]):
        logging.warning("GitLab URL/PAT/project ausentes; variável %s não registrada.", key)
        return
    url = f"{base.rstrip('/')}/api/v4/projects/{project}/variables/{key}"
    headers = {
        'PRIVATE-TOKEN': token,
        'Content-Type': 'application/json',
        'Accept': 'application/json',
    }
    data = json.dumps({'value': value, 'masked': masked}).encode('utf-8')
    req = request.Request(url, data=data, headers=headers, method='PUT')
    try:
        with request.urlopen(req, timeout=20) as response:
            response.read()
        logging.info("Variável GitLab %s atualizada.", key)
        return
    except Exception as e:
        if getattr(e, 'code', None) != 404:
            logging.warning("Falha ao atualizar variável GitLab %s: %s", key, e)
            return
    # A variável ainda não existe: cria no projeto.
    req = request.Request(
        f"{base.rstrip('/')}/api/v4/projects/{project}/variables",
        data=json.dumps({'key': key, 'value': value, 'masked': masked}).encode('utf-8'),
        headers=headers,
        method='POST',
    )
    try:
        with request.urlopen(req, timeout=20) as response:
            response.read()
        logging.info("Variável GitLab %s criada.", key)
    except Exception as e:
        logging.warning("Falha ao criar variável GitLab %s: %s", key, e)

def printObj(obj):
    if obj != None :
        print( f"{json.dumps(obj, indent=2)}")
    else:
        print('None')

def getProjectId(name):
    result = coolify('/projects') or []
    for project in result:
        if project.get('name') == name:
            return project['uuid']

    logging.info("Projeto '%s' não existe; criando no Coolify...", name)
    created = coolify(
        path='/projects',
        _method='POST',
        _data={'name': name},
    )
    if isinstance(created, dict) and created.get('uuid'):
        return created['uuid']

    result = coolify('/projects') or []
    for project in result:
        if project.get('name') == name:
            return project['uuid']

    logging.error("Não foi possível criar/encontrar o projeto '%s'.", name)
    return None


def getServerId(name):
    result = coolify('/servers')
    if len(result) > 0 and any(s['name'] == name for s in result):
        return list(filter(lambda s : s['name'] == name, result))[0]['uuid']

def getAplicationId(name, domains = []):
    result = coolify('/applications')
    if result == None or not any(a['name'] == name for a in result):
        
        coolify(
            path='/applications/public',
            _method='POST',
            _data={
                'project_uuid': project_uuid,
                'server_uuid': server_uuid,
                'environment_uuid': environment_uuid,
                'git_repository': REPOSITORY_URL,
                'git_branch': 'main',
                'build_pack': 'dockercompose',
                'ports_exposes': '8080',
                'docker_compose_location': '/docker-compose.yml',
                'name': name,
                'is_static': False,
                'docker_compose_custom_build_command': 'docker compose --profile prod build',
                'docker_compose_custom_start_command': 'docker compose --env-file .env --profile prod up -d',
                'docker_compose_domains': domains

            }
        )
        result = coolify('/applications')
        return list(filter(lambda a : a['name'] == name, result))[0]['uuid'], True
    return list(filter(lambda a : a['name'] == name, result))[0]['uuid'], False

def getEnvironmentId(project_uuid, name):
    result = coolify(f'/projects/{project_uuid}/{name}')
    if result == None:
        coolify(
            path=f'/projects/{project_uuid}/environments',
            _method = 'POST',
            _data = {'name': name}
        )
        result = coolify(f'/projects/{project_uuid}/{name}')
    return result['uuid']

def cleanAplications():
    result = coolify('/applications')
    if result == None:
        return
    for app in result:
        #printObj(app)
        data = {'uuid': app['uuid']}
        destination_uuid = (app.get('destination') or {}).get('uuid')
        if destination_uuid:
            data['destination_uuid'] = destination_uuid
        coolify(
                path=f"/applications/{app['uuid']}",
                _method='DELETE',
                _data=data
        )

def addEnvVar(application_uuid, **properts):
    coolify(
            path=f'/applications/{application_uuid}/envs',
            _method='POST',
            _data=properts
    )

def deploy(application_uuid, force = False):
    force_value = 'true' if force else 'false'
    printObj(
       coolify(
           path=f'/deploy?uuid={application_uuid}&force={force_value}',
           _method='POST'
       )
    )

if __name__ == '__main__':
    args = set(sys.argv[1:])
    ensure_only = '--ensure' in args
    no_deploy = '--no-deploy' in args

    ENVIRONMENT = 'test'
    docker_compose_domains = [
        {
            "name": "java",
            "domain": "https://todo.test"
        }
    ]
    loadEnvFile('./ci/secrets/coolify.env')
    loadEnvFile('./ci/secrets/lab-secrets.env')

    # No host, usa a porta local do Coolify; evita depender do DNS .test.
    HOST = os.getenv('COOLIFY_HOST_URL', HOST).rstrip('/')

    TOKEN = os.getenv('COOLIFY_TOKEN', None)
    #REPOSITORY_URL = os.getenv("PROJECT_HTTP_URL") or REPOSITORY_URL
    print(REPOSITORY_URL)
    if not ensure_only:
        cleanAplications()
    
    project_uuid = getProjectId(PROJECT_NAME)
    if not project_uuid:
        raise SystemExit(f"não foi possível criar/encontrar o projeto '{PROJECT_NAME}'")
    environment_uuid = getEnvironmentId(project_uuid, ENVIRONMENT)
    server_uuid = getServerId('localhost')
    if not server_uuid:
        raise SystemExit("servidor 'localhost' não encontrado no Coolify")
    application_uuid, app_created = getAplicationId('ToDo', docker_compose_domains)
    if not application_uuid:
        raise SystemExit("não foi possível criar/encontrar a aplicação 'ToDo'")

    # Mantém o job de deploy do GitLab apontando para a aplicação criada acima.
    # COOLIFY_URL aqui é a URL interna vista pelos containers do Runner.
    gitlabVariable('COOLIFY_URL', os.getenv('COOLIFY_CI_URL', 'http://coolify:8080'))
    gitlabVariable('COOLIFY_RESOURCE_UUID', application_uuid)
    if os.getenv('COOLIFY_TOKEN'):
        gitlabVariable(
            'COOLIFY_TOKEN_B64',
            base64.b64encode(os.environ['COOLIFY_TOKEN'].encode('utf-8')).decode('ascii'),
            masked=True,
        )

    envs = {}
    # The Coolify application deploys with the prod profile, so use the
    # production template (DB_URL points to db-prod, not db).
    loadEnvFile('example.prod-template.env', envs)

    existing = coolify(f'/applications/{application_uuid}/envs') or []
    existing_keys = {
        entry.get('key')
        for entry in existing
        if isinstance(entry, dict) and entry.get('key')
    }
    for _key, _value in envs.items():
        if app_created or _key not in existing_keys:
            addEnvVar(
                    application_uuid,
                    key = _key,
                    value = _value
                )

    if no_deploy:
        logging.info("Aplicação '%s' pronta; deploy não disparado (--no-deploy).", application_uuid)
    else:
        deploy(application_uuid, True)
