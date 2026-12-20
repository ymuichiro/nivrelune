"""Offline release and public-source regression tests. No credentials, Git remote or Apple tools needed."""
import base64
import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import textwrap
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]


def load(rel):
    spec = importlib.util.spec_from_file_location(Path(rel).stem, ROOT/rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


pub, sign, payload = (load(f) for f in ('Scripts/public.py', 'Scripts/sign.py', 'Packaging/payload.py'))


class Policy(unittest.TestCase):
    def test_private_samples(self):
        for text in (b'person'+b'@' + b'example.invalid', b'/Users'+b'/local/test',
                     b'090'+b'-0000-0000', b'github_' + b'pat_'+b'b'*35,
                     b'-----BEGIN '+b'PRIVATE KEY-----', b'abc\x00def', b'\x80',
                     b'https://host.invalid/?'+b'sig='+b'X'*40):
            self.assertTrue(pub.findings('README.md', text))
        for name in ('private.p12', 'logs/voice.v2', 'test.wav', 'build/a.txt',
                     'Docs/../README.md', 'a.zip', '.env', 'Worker/Assets/Models/example.h'):
            self.assertTrue(pub.findings(name, b'data'))
        self.assertFalse(pub.findings('App/UI.swift', '入力マイク'.encode()))

    def test_production_sources(self) -> None:
        for directory in ('Audio', 'Driver', 'App', 'Worker', 'Core/src'):
            for path in (ROOT / directory).rglob('*'):
                if 'Tests' in path.parts or 'Assets' in path.parts:
                    continue
                self.assertNotIn(path.suffix, {'.cc', '.cpp', '.hpp', '.mm', '.cxx'}, str(path))
        for path in (ROOT / 'App').glob('*.swift'):
            self.assertNotIn('NL_DEVELOPMENT_RECORDING', path.read_text())
        self.assertNotIn('NL_DEVELOPMENT_RECORDING', (ROOT / 'build.sh').read_text())

    def test_version_and_entitlements(self):
        version = (ROOT/'VERSION').read_text().strip()
        self.assertRegex(version, r'^\d+\.\d+\.\d+$')
        builds = set()
        for target in ('App', 'Driver'):
            plist = plistlib.loads((ROOT/target/'Info.plist').read_bytes())
            self.assertEqual(plist['CFBundleShortVersionString'], version)
            self.assertEqual(plist['CFBundleIdentifier'], 'jp.nivrelune.'+target.lower())
            builds.add(plist['CFBundleVersion'])
        self.assertEqual(len(builds), 1)
        dist = ET.parse(ROOT/'Packaging/Distribution.xml')
        self.assertEqual(dist.find('pkg-ref').get('version'), version)
        self.assertEqual(dist.find('title').text, 'Nivrelune '+version)
        self.assertEqual(plistlib.loads((ROOT/'Packaging/App.entitlements').read_bytes()),
                         {'com.apple.security.device.audio-input': True})

    def test_installer_has_no_restart_requirement(self) -> None:
        dist: ET.ElementTree = ET.parse(ROOT/'Packaging/Distribution.xml')
        self.assertEqual([version.get('min') for version in dist.iter('os-version')], ['15.0'])
        for package in dist.iter('pkg-ref'):
            self.assertIn(package.get('onConclusion'), (None, 'None'))
            self.assertNotIn('onConclusionScript', package.attrib)

    def test_automation_boundary(self):
        ci, release = [(ROOT/'.github/workflows'/p).read_text() for p in ('ci.yml', 'release.yml')]
        for ref in re.findall(r'uses:\s*(\S+)', ci+release):
            self.assertTrue(ref == './.github/workflows/ci.yml' or
                            re.fullmatch(r'actions/[\w-]+@[a-f0-9]{40}', ref))
        for marker in ('pull_request_target', 'secrets: inherit', 'self-hosted', 'write-all'):
            self.assertNotIn(marker, ci+release)
        for key in ('id-token: write', 'contents: write', 'secrets.', '--live', 'apple-signing'):
            self.assertNotIn(key, ci)
        self.assertIn('environment: apple-signing', release)
        self.assertEqual(release.count('id-token: write'), 1)
        self.assertEqual(release.count('contents: write'), 1)
        signer = release.split('\n  sign:')[1].split('\n  draft:')[0]
        self.assertIn('id-token: write', signer)
        self.assertNotIn('contents: write', signer)
        self.assertIn('refs/heads/main', signer)
        self.assertNotIn('bash build.sh', signer)
        self.assertIn('--draft --verify-tag', release)
        self.assertNotIn('--target', release)
        self.assertNotRegex(ci, r'(?m)^  (?:pull_request|push:\n    branches):')
        self.assertEqual(release.count('/commits/refs/tags/$RELEASE_TAG'), 3)

    def test_release_build_requires_exact_existing_tag(self) -> None:
        release = (ROOT/'.github/workflows/release.yml').read_text()
        check = release.split('- name: Check version and source\n', 1)[1]
        check = check.split('        run: |\n', 1)[1].split('      - name:', 1)[0]
        mocked_cli = textwrap.dedent('''\
            git() { printf '%s\\n' "$GITHUB_SHA"; }
            gh() {
              [[ "$2" == "repos/group/component/commits/refs/tags/$EXPECTED_TAG" ]] || exit 2
              [[ -n "$TAG_SHA" ]] || exit 1
              printf '%s\\n' "$TAG_SHA"
            }
        ''')
        digest: str = '1'*40
        version: str = (ROOT/'VERSION').read_text().strip()
        tag: str = 'v'+version
        with tempfile.TemporaryDirectory() as directory:
            output: Path = Path(directory)/'output'
            for requested, resolved in ((tag, digest), (tag, ''), (tag, '2'*40), ('v0.0.0', digest)):
                with self.subTest(requested=requested, resolved=resolved):
                    output.write_text('')
                    result = subprocess.run(
                        ['/bin/bash', '-e', '-o', 'pipefail', '-c', mocked_cli + textwrap.dedent(check)],
                        cwd=ROOT, env=dict(os.environ, GITHUB_SHA=digest, GITHUB_OUTPUT=str(output),
                                           GITHUB_REPOSITORY='group/component', RELEASE_TAG=requested,
                                           EXPECTED_TAG=tag, TAG_SHA=resolved), check=False)
                    if (requested, resolved) == (tag, digest):
                        self.assertEqual(result.returncode, 0)
                        self.assertEqual(output.read_text(), f'tag={tag}\nversion={version}\n')
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertEqual(output.read_text(), '')

    def test_environments_are_scoped(self):
        setup = load('Scripts/apple.py')
        repo = {'full_name': 'group/component', 'id': 2, 'owner': {'id': 1}}
        self.assertEqual(setup.credential(repo, False)['subject'],
                         'repo:group@1/component@2:environment:apple-signing')
        self.assertEqual(setup.credential(repo, True)['subject'],
                         'repo:group/component:environment:apple-signing')

    def test_vault_import_removes_files(self):
        setup = load('Scripts/apple.py')
        with tempfile.TemporaryDirectory() as folder, patch.object(setup.subprocess, 'run') as run:
            data = {'app-password': b'private material'}
            run.side_effect = subprocess.CalledProcessError(1, ['az'])
            with self.assertRaises(subprocess.CalledProcessError):
                setup.write(Path(folder), 'test-vault', data)
            self.assertNotIn('private material', str(run.call_args))
            self.assertEqual(list(Path(folder).iterdir()), [])

    def test_team_match(self):
        team = 'T'*10
        name = 'Developer ID '+'Application: Local ('+team+')'
        names = '1) "'+name+'"'
        self.assertEqual(sign.identity(names, 'Application', team), name)
        for invalid in ('', names+names, names.lower()):
            with self.assertRaises(ValueError):
                sign.identity(invalid, 'Application', team)

    def test_masked_environment(self):
        with patch.dict(os.environ, {'ACTIONS_ID_TOKEN_REQUEST_TOKEN': 'sensitive', 'GITHUB_TOKEN': 'sensitive',
                                     'APP_SIGN_ID': 'sensitive', 'DYLD_INSERT_LIBRARIES': 'sensitive'}):
            self.assertNotIn('sensitive', sign.clean_env().values())

    def test_vault_routing(self):
        url = 'https://pipelines.actions.githubusercontent.com/test?x=1'
        cfg = dict(AZURE_TENANT_ID='00000000-0000-0000-0000-000000000000',
                   AZURE_CLIENT_ID='00000000-0000-0000-0000-000000000001', AZURE_VAULT_NAME='test-vault',
                   ACTIONS_ID_TOKEN_REQUEST_URL=url, ACTIONS_ID_TOKEN_REQUEST_TOKEN='request')
        with patch.dict(os.environ, cfg), patch.object(sign, 'request') as request:
            request.side_effect = [{'value': 'jwt'}, {'access_token': 'kv'}]+[{'value': 'demo'}]*7
            state = sign.vault()
            self.assertEqual(len(state), 7)
            calls = request.call_args_list
            self.assertEqual(calls[0].args[1], 'request')
            self.assertEqual(calls[1].kwargs['form']['client_assertion'], 'jwt')
            for c in calls[2:]:
                self.assertTrue(c.args[0].startswith('https://test-vault.vault.azure.net/secrets/apple-'))
                self.assertEqual(c.args[1], 'kv')
        for k, bad in [('AZURE_VAULT_NAME', 'bad.example.invalid'), ('AZURE_TENANT_ID', '../'),
                       ('ACTIONS_ID_TOKEN_REQUEST_URL', url.replace('.com/', '.com.invalid/'))]:
            with patch.dict(os.environ, dict(cfg, **{k: bad})), patch.object(sign, 'request') as spy:
                with self.assertRaises(ValueError):
                    sign.vault()
                spy.assert_not_called()
        with self.assertRaises(ValueError):
            sign.NoRedirect().redirect_request()

    def test_keychain_cleanup_on_failure(self):
        fake = {name: 'Z'*10 for name in sign.NAMES}
        fake['notary-issuer-id'] = '00000000-0000-0000-0000-000000000002'
        fake['notary-key'] = base64.b64encode(b'-----BEGIN '+b'PRIVATE KEY-----').decode()
        fake['app-p12'] = base64.b64encode(b'test').decode()

        def run(*args):
            if args[0] == 'import':
                raise subprocess.CalledProcessError(1, ['import'])
            return '"original"'

        with tempfile.TemporaryDirectory() as tmp, patch.object(sign, 'security', side_effect=run) as mock:
            with self.assertRaises(subprocess.CalledProcessError):
                sign.sign(Path(tmp), fake, 'Z'*10, '0'*64)
            self.assertEqual(mock.call_args_list[-2].args[-1], 'original')
            self.assertEqual(mock.call_args_list[-1].args[0], 'delete-keychain')

    def test_payload_substitution(self):
        data = b'fixture'
        digest = hashlib.sha256(data).hexdigest()
        lock = {k: digest for k in payload.locked()}
        with tempfile.TemporaryDirectory() as tmp, patch.object(payload, 'locked', return_value=lock):
            root = Path(tmp)
            items = dict.fromkeys(payload.BIN, data)
            for name, folder in ((payload.APP, 'App'), (payload.DRIVER, 'Driver')):
                items[name+'Info.plist'] = (ROOT/folder/'Info.plist').read_bytes()
            for m in payload.MODEL:
                items[payload.APP+'Resources/Models/'+m] = data
            for n in (ROOT/'Worker/Notices').iterdir():
                items[payload.APP+'Resources/Notices/'+n.name] = n.read_bytes()
            items[payload.APP+'Resources/Notices/Nivrelune-MIT.txt'] = (ROOT/'LICENSE').read_bytes()
            items[payload.APP+'Resources/Nivrelune.icns'] = data
            for name, raw in items.items():
                (root/name).parent.mkdir(parents=True, exist_ok=True)
                (root/name).write_bytes(raw)
            approved = payload.validate(root, normalize=True, local=True)
            worker = root/payload.APP/'MacOS/NivreluneWorker'
            self.assertTrue(os.access(worker, os.X_OK))
            worker.write_bytes(b'substitution')
            with self.assertRaises(ValueError):
                payload.validate(root, approved, local=True)
            worker.write_bytes(data)
            extra = root/'hidden'
            extra.symlink_to(worker)
            with self.assertRaises(ValueError):
                payload.validate(root, local=True)
            extra.unlink()
            extra.write_bytes(data)
            with self.assertRaises(ValueError):
                payload.validate(root, local=True)
            extra.unlink()
            with self.assertRaises(ValueError):
                payload.validate(root)  # Distribution always includes the native worker.
            mlx_files = dict.fromkeys(payload.mlx_locked(), digest)
            with patch.object(payload, 'mlx_locked', return_value=mlx_files):
                mlx_worker = root/payload.APP/'MacOS/NivreluneWorkerMLX'
                mlx_worker.write_bytes(data)
                for local in (True, False):
                    with self.assertRaises(ValueError):
                        payload.validate(root, local=local)
                for name in mlx_files:
                    (root/name).write_bytes(data)
                approved_mlx = payload.validate(root, normalize=True)
                self.assertTrue(os.access(mlx_worker, os.X_OK))
                self.assertEqual(payload.validate(root, local=True), approved_mlx)
                mlx_worker.write_bytes(b'substituted code')
                with self.assertRaises(ValueError):
                    payload.validate(root, approved_mlx)
                mlx_worker.write_bytes(data)
                (root/next(iter(mlx_files))).write_bytes(b'corrupt')
                with self.assertRaises(ValueError):
                    payload.validate(root)
                for name in mlx_files:
                    (root/name).unlink()
                mlx_worker.unlink()
            (root/payload.APP/'Resources/Models'/payload.MODEL[0]).write_bytes(b'wrong')
            with self.assertRaises(ValueError):
                payload.validate(root, local=True)



if __name__ == '__main__':
    unittest.main(verbosity=2)
