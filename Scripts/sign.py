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

ROOT = Path(__file__).resolve().parents[1]
UUID = r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}'
APPLE_SECRETS = {
    'app-p12': 'APPLE_APP_P12_BASE64',
    'app-password': 'APPLE_APP_P12_PASSWORD',
    'installer-p12': 'APPLE_INSTALLER_P12_BASE64',
    'installer-password': 'APPLE_INSTALLER_P12_PASSWORD',
    'notary-key': 'APPLE_NOTARY_KEY_BASE64',
    'notary-key-id': 'APPLE_NOTARY_KEY_ID',
    'notary-issuer-id': 'APPLE_NOTARY_ISSUER_ID',
}
STAGE = 'preflight'


def require(ok):
    if not ok:
        raise ValueError('invalid configuration or response')


def setting(name, pattern):
    value = os.environ[name]
    require(re.fullmatch(pattern, value))
    return value


def apple_credentials() -> dict[str, str]:
    global STAGE
    values: dict[str, str] = {}
    for key, name in APPLE_SECRETS.items():
        STAGE = 'Apple signing configuration / '+name
        value = os.environ.pop(name, '')
        require(bool(value))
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
    return {**{k: os.environ[k] for k in ('HOME', 'TMPDIR', 'DEVELOPER_DIR', 'LANG', 'SPARKLE_PUBLIC_KEY')
               if os.environ.get(k)}, 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'GITHUB_ACTIONS': 'true', 'ORT_DISABLE_TELEMETRY': '1'}


def security(*args):
    p = subprocess.run(['/usr/bin/security', *map(str, args)], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       env=clean_env(), timeout=60, check=True)
    return p.stdout.decode()


def sign(directory: Path, state: dict[str, str], team: str, digest: str,
         sparkle_private_key: str) -> None:
    global STAGE
    STAGE = 'key material format'
    require(re.fullmatch(UUID, state['notary-issuer-id']))
    require(re.fullmatch(r'[A-Z0-9]{10}', state['notary-key-id']))
    key = directory/'key.p8'
    key.write_bytes(decode(state['notary-key']))
    require(key.read_bytes().startswith(b'-----BEGIN '+b'PRIVATE KEY-----'))
    ed_key = directory/'sparkle.key'
    with ed_key.open('x', encoding='ascii') as handle:
        ed_key.chmod(0o600)
        handle.write(sparkle_private_key)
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
                   SPARKLE_PRIVATE_KEY_FILE=str(ed_key),
                   NOTARY_KEY=str(key), NOTARY_KEY_ID=state['notary-key-id'],
                   NOTARY_ISSUER_ID=state['notary-issuer-id'])
        STAGE = 'Sparkle key verification, signing, notarization and verification'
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
        STAGE = 'update archive notarization and Sparkle signatures'
        subprocess.run(['/bin/bash', 'Scripts/update-release.sh', str(ROOT/'build/incoming/root')],
                       cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=2700, check=True)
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
    STAGE = 'Sparkle key configuration'
    require(len(decode(os.environ['SPARKLE_PUBLIC_KEY'])) == 32)
    sparkle_private_key = os.environ.pop('SPARKLE_PRIVATE_ED_KEY', '').strip()
    require(len(decode(sparkle_private_key)) in (32, 96))
    state = apple_credentials()
    STAGE = 'payload validation'
    team = setting('APPLE_TEAM_ID', r'[A-Z0-9]{10}')
    digest = setting('PAYLOAD_SHA256', r'[a-f0-9]{64}')
    subprocess.run([sys.executable, '-IB', 'Packaging/payload.py', 'build/incoming/root', digest],
                   check=True, cwd=ROOT, env=clean_env())
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='signing-', dir=os.environ['RUNNER_TEMP']) as temp:
        sign(Path(temp), state, team, digest, sparkle_private_key)
    STAGE = 'export'
    version = (ROOT/'VERSION').read_text().strip()
    require(re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version))
    output = ROOT/'build/signed'
    output.mkdir()
    source = ROOT/'build/incoming/publishing'
    for path in source.iterdir():
        require(path.is_file() and not path.is_symlink())
        require(re.fullmatch(r'SHA256SUMS|appcast(?:-driver-[1-9][0-9]*)?\.xml|Nivrelune-'
                             +re.escape(version)+r'-driver-[1-9][0-9]*-release\.(pkg|zip)', path.name))
        shutil.copyfile(path, output/path.name)
    print('PASS signed package, accepted notarization, stapled ticket and Gatekeeper')


def interrupted(*_):
    raise InterruptedError()


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt):
        sys.exit('Signing stopped safely at '+STAGE+'. See the distributor section of README.md.')
