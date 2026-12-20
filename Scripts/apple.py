"""Local administrator utility. Never used in Actions. No writes without the explicit vault command."""
import argparse
import base64
import getpass
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def credential(repo, legacy):
    owner, name = repo['full_name'].split('/')
    repo_id = int(repo['id'])
    owner_id = int(repo['owner']['id'])
    if repo_id <= 0 or owner_id <= 0 or not re.fullmatch(r'[\w.-]+/[\w.-]+', repo['full_name'], re.ASCII):
        raise ValueError()
    if not legacy:
        owner += '@'+str(owner_id)
        name += '@'+str(repo_id)
    return {'name': f'apple-{repo_id}', 'issuer': 'https://token.actions.githubusercontent.com',
            'subject': f'repo:{owner}/{name}:environment:apple-signing',
            'audiences': ['api://AzureADTokenExchange']}


def read_key(prompt, ext):
    path = Path(input(prompt).strip()).expanduser()
    if path.suffix != ext or path.is_symlink() or not path.is_file() or path.stat().st_size > 18000:
        raise ValueError()
    data = path.read_bytes()
    if not data or (ext == '.p8' and not data.startswith(b'-----BEGIN '+b'PRIVATE KEY-----')):
        raise ValueError()
    return base64.b64encode(data)


def write(directory, vault, values):
    for key, data in values.items():
        path = directory/'value'
        try:
            with path.open('xb') as f:
                f.write(data)
            subprocess.run(['az', 'keyvault', 'secret', 'set', '--vault-name', vault,
                            '--name', 'apple-'+key, '--file', str(path), '--encoding', 'utf-8',
                            '--only-show-errors', '--output', 'none'], check=True, timeout=90,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print('Stored apple-'+key)
        finally:
            path.unlink(missing_ok=True)


def provision(name):
    if (not sys.stdin.isatty() or not sys.stderr.isatty() or os.environ.get('CI')
            or not re.fullmatch('[a-zA-Z][a-zA-Z0-9-]{1,22}[a-zA-Z0-9]', name)):
        raise ValueError()
    os.umask(0o077)
    values = {}
    for kind in ('app', 'installer'):
        values[kind+'-p12'] = read_key(kind+' p12 path: ', '.p12')
        pw = getpass.getpass(kind+' p12 password: ')
        if not pw or pw != getpass.getpass('Repeat password: '):
            raise ValueError()
        values[kind+'-password'] = pw.encode('utf-8')
    values['notary-key'] = read_key('Team API key path: ', '.p8')
    key_id = getpass.getpass('Key ID: ').strip()
    issuer = getpass.getpass('Issuer ID: ').strip()
    if (not re.fullmatch(r'[A-Z0-9]{10}', key_id) or
            not re.fullmatch(r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}', issuer)):
        raise ValueError()
    values['notary-key-id'] = key_id.encode('ascii')
    values['notary-issuer-id'] = issuer.encode('ascii')
    print('This will create new versions of seven secrets in vault '+name+'.')
    if input('Type the vault name to proceed: ') != name:
        sys.exit('Cancelled before upload.')
    with tempfile.TemporaryDirectory() as temp:
        write(Path(temp), name, values)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest='action', required=True)
    subject = commands.add_parser('subject', help='Print an Entra credential JSON using GitHub CLI metadata.')
    subject.add_argument('repository', metavar='OWNER/REPO')
    subject.add_argument('--legacy', action='store_true')
    commands.add_parser('vault', help='Populate an existing dedicated Azure vault.').add_argument('name')
    args = parser.parse_args()
    try:
        if args.action == 'subject':
            if not re.fullmatch(r'[\w.-]+/[\w.-]+', args.repository, re.ASCII):
                raise ValueError()
            repo = json.loads(subprocess.check_output(['gh', 'api', 'repos/'+args.repository], timeout=30))
            print(json.dumps(credential(repo, args.legacy), indent=2))
        else:
            provision(args.name)
    except (ValueError, OSError, subprocess.SubprocessError, KeyboardInterrupt, EOFError):
        sys.exit('Stopped. Check input, CLI login and permissions. Verify any completed vault versions before retrying.')
