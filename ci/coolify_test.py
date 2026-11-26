#!/bin/python3.14 

from click.decorators import R
import uuid
import secrets
import urllib.request as request
import os 
import json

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

def printObj(obj):
    if obj != None :
        print( f"{json.dumps(obj, indent=2)}")
    else:
        print('None')

def getProjectId(name):
    result = coolify('/projects')
    if len(result) > 0 and any(p['name'] == name for p in result):
        return list(filter(lambda p : p['name'] == name, result))[0]['uuid']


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
    return list(filter(lambda a : a['name'] == name, result))[0]['uuid']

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
    ENVIRONMENT = 'test'
    docker_compose_domains = [
        {
            "name": "java",
            "domain": "https://todo.test"
        }
    ]
    loadEnvFile('./ci/secrets/coolify.env')
    loadEnvFile('./ci/secrets/lab-secrets.env')
    
    TOKEN = os.getenv('COOLIFY_TOKEN', None)
    #REPOSITORY_URL = os.getenv("PROJECT_HTTP_URL") or REPOSITORY_URL
    print(REPOSITORY_URL)
    cleanAplications()
    
    project_uuid = getProjectId(PROJECT_NAME)
    environment_uuid = getEnvironmentId(project_uuid, ENVIRONMENT);
    server_uuid = getServerId('localhost')
    application_uuid = getAplicationId('ToDo', docker_compose_domains)

    envs = {}
    # The Coolify application deploys with the prod profile, so use the
    # production template (DB_URL points to db-prod, not db).
    loadEnvFile('example.prod-template.env', envs)

    for _key, _value in envs.items():
        addEnvVar(
                application_uuid,
                key = _key,
                value = _value
            )
    deploy(application_uuid, True)
