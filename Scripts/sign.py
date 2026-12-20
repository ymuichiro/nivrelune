"""Protected GitHub Actions job. No third-party modules. Never run staged binaries."""
import base64
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
UUID = r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}'
NAMES = ('app-p12', 'app-password', 'installer-p12', 'installer-password',
         'notary-key', 'notary-key-id', 'notary-issuer-id')
STAGE = 'preflight'


def require(ok):
    if not ok:
        raise ValueError('invalid configuration or response')


def setting(name, pattern):
    value = os.environ[name]
    require(re.fullmatch(pattern, value))
    return value


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise ValueError('redirect denied')


def request(url, token=None, form=None):
    headers = {'Accept': 'application/json'}
    if token:
        headers['Authorization'] = 'Bearer ' + token
    data = None if form is None else urllib.parse.urlencode(form).encode()
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with client.open(urllib.request.Request(url, data, headers), timeout=25) as response:
        require(response.status == 200)
        return json.loads(response.read(131072))


def vault():
    global STAGE
    STAGE = 'OIDC configuration'
    tenant = setting('AZURE_TENANT_ID', UUID)
    client = setting('AZURE_CLIENT_ID', UUID)
    store = setting('AZURE_VAULT_NAME', r'[a-zA-Z][a-zA-Z0-9-]{1,22}[a-zA-Z0-9]')
    url = os.environ['ACTIONS_ID_TOKEN_REQUEST_URL']
    parts = urllib.parse.urlsplit(url)
    require(parts.scheme == 'https' and parts.hostname and
            parts.hostname.endswith('.actions.githubusercontent.com') and
            parts.username is None and parts.port in (443, None) and not parts.fragment)
    url += ('&' if parts.query else '?') + urllib.parse.urlencode({'audience': 'api://AzureADTokenExchange'})
    STAGE = 'GitHub OIDC token'
    assertion = request(url, os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN'])['value']
    STAGE = 'Entra federated credential'
    token = request('https://login.microsoftonline.com/'+tenant+'/oauth2/v2.0/token', form={
        'client_id': client, 'scope': 'https://vault.azure.net/.default',
        'grant_type': 'client_credentials', 'client_assertion': assertion,
        'client_assertion_type': 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
    })['access_token']
    values = {}
    for key in NAMES:
        STAGE = 'Key Vault read / apple-'+key
        value = request('https://'+store+'.vault.azure.net/secrets/apple-'+key+'?api-version=7.4',
                        token)['value']
        require(isinstance(value, str) and value and '\0' not in value)
        values[key] = value
    return values


def decode(value):
    return base64.b64decode(value.strip(), validate=True)


def identity(names, purpose, team):
    # Select exactly one full common name. Never print it in the Actions log.
    prefix = 'Developer ID ' + purpose + ': '
    matches = [s for s in re.findall(r'"([^"\r\n]+)"', names)
               if s.startswith(prefix) and s.endswith(' ('+team+')')]
    require(len(matches) == 1)
    return matches[0]


def clean_env():
    return {**{k: os.environ[k] for k in ('HOME', 'TMPDIR', 'DEVELOPER_DIR', 'LANG')
               if os.environ.get(k)}, 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'GITHUB_ACTIONS': 'true', 'ORT_DISABLE_TELEMETRY': '1'}


def security(*args):
    p = subprocess.run(['/usr/bin/security', *map(str, args)], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       env=clean_env(), timeout=60, check=True)
    return p.stdout.decode()


def sign(directory, state, team, digest):
    global STAGE
    STAGE = 'key material format'
    require(re.fullmatch(UUID, state['notary-issuer-id']))
    require(re.fullmatch(r'[A-Z0-9]{10}', state['notary-key-id']))
    key = directory/'key.p8'
    key.write_bytes(decode(state['notary-key']))
    require(key.read_bytes().startswith(b'-----BEGIN '+b'PRIVATE KEY-----'))
    chain = directory/'ephemeral.keychain-db'
    password = secrets.token_hex(32)
    STAGE = 'temporary keychain'
    old = shlex.split(security('list-keychains', '-d', 'user'))
    require(old)
    security('create-keychain', '-p', password, chain)
    try:
        security('set-keychain-settings', '-lut', '3600', chain)
        security('unlock-keychain', '-p', password, chain)
        security('list-keychains', '-d', 'user', '-s', chain, *old)
        for kind in ('app', 'installer'):
            STAGE = 'certificate import / '+kind
            p12 = directory/(kind+'.p12')
            p12.write_bytes(decode(state[kind+'-p12']))
            security('import', p12, '-k', chain, '-f', 'pkcs12', '-P', state[kind+'-password'],
                     '-T', '/usr/bin/codesign', '-T', '/usr/bin/productbuild', '-T', '/usr/bin/productsign')
            p12.unlink()
        STAGE = 'identity verification'
        security('set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s', '-k', password, chain)
        names = security('find-identity', '-v', '-p', 'basic', chain)
        env = dict(clean_env(), APPLE_TEAM_ID=team, PAYLOAD_SHA256=digest,
                   APP_SIGN_ID=identity(names, 'Application', team),
                   INSTALLER_SIGN_ID=identity(names, 'Installer', team),
                   NOTARY_KEY=str(key), NOTARY_KEY_ID=state['notary-key-id'],
                   NOTARY_ISSUER_ID=state['notary-issuer-id'])
        STAGE = 'signing, notarization and verification'
        # Even names, issuer IDs and certificate diagnostics stay out of public logs.
        result = subprocess.run(['/bin/bash', 'Packaging/package.sh', 'release',
                                 str(ROOT/'build/incoming/root')], cwd=ROOT, env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, timeout=2700)
        if result.returncode:
            report = ROOT/'build/incoming/notary.json'
            if report.is_file() and report.stat().st_size < 32768:
                status = json.loads(report.read_bytes()).get('status')
                if status in ('Invalid', 'Rejected', 'Accepted', 'In Progress'):
                    STAGE += ' (notary status '+status+')'
            raise RuntimeError()
    finally:
        try:
            security('list-keychains', '-d', 'user', '-s', *old)
        finally:
            security('delete-keychain', chain)


def main():
    global STAGE
    require(sys.platform == 'darwin' and os.environ['GITHUB_ACTIONS'] == 'true')
    require(os.environ['GITHUB_EVENT_NAME'] == 'workflow_dispatch')
    require(os.environ['GITHUB_REF'] == 'refs/heads/main')
    team = setting('APPLE_TEAM_ID', r'[A-Z0-9]{10}')
    digest = setting('PAYLOAD_SHA256', r'[a-f0-9]{64}')
    subprocess.run([sys.executable, '-IB', 'Packaging/payload.py', 'build/incoming/root', digest],
                   check=True, cwd=ROOT, env=clean_env())
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='signing-', dir=os.environ['RUNNER_TEMP']) as temp:
        sign(Path(temp), vault(), team, digest)
    STAGE = 'export'
    version = (ROOT/'VERSION').read_text().strip()
    require(re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version))
    output = ROOT/'build/signed'
    output.mkdir()
    for name in ('Nivrelune-'+version+'-release.pkg', 'SHA256SUMS'):
        shutil.copyfile(ROOT/'build/incoming'/name, output/name)
    print('PASS signed package, accepted notarization, stapled ticket and Gatekeeper')


def interrupted(*_):
    raise InterruptedError()


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt):
        sys.exit('Signing stopped safely at '+STAGE+'. See Docs/release.md.')
