"""Offline release and public-source regression tests. No credentials, Git remote or Apple tools needed."""
import base64
import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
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
        self.assertFalse(pub.findings('Package.resolved', (ROOT/'Package.resolved').read_bytes()))
        self.assertTrue(pub.findings('other.resolved', b'{}'))

    def test_public_inventory_handles_unstaged_deletion(self) -> None:
        isolated_env = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, isolated_env, clear=True):
            root = Path(tmp).resolve()
            manifest = root/'Scripts/source-files.txt'
            manifest.parent.mkdir()
            removed = root/'removed.py'
            kept = root/'kept.py'
            kept.write_text('print("kept")\n')
            removed.write_text('print("removed")\n')
            manifest.write_text('Scripts/source-files.txt\nkept.py\nremoved.py\n')
            subprocess.run(['git', 'init', '-q'], cwd=root, check=True)
            subprocess.run(['git', 'add', '--', 'Scripts/source-files.txt', 'kept.py', 'removed.py'],
                           cwd=root, check=True)
            removed.unlink()
            manifest.write_text('Scripts/source-files.txt\nkept.py\n')
            with patch.object(pub, 'ROOT', root):
                self.assertEqual(set(pub.verify()), {'Scripts/source-files.txt', 'kept.py'})
                # A staged unsafe blob must still be rejected even if its working copy was removed.
                removed.write_bytes(b'-----BEGIN '+b'PRIVATE KEY-----')
                subprocess.run(['git', 'add', '--', 'removed.py'], cwd=root, check=True)
                removed.unlink()
                with self.assertRaisesRegex(ValueError, 'unsafe staged content'):
                    pub.verify()

    def test_production_sources(self) -> None:
        for directory in ('Audio', 'Driver', 'App', 'UIComponents', 'Worker', 'Core/src'):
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
        app = plistlib.loads((ROOT/'App/Info.plist').read_bytes())
        driver = plistlib.loads((ROOT/'Driver/Info.plist').read_bytes())
        self.assertEqual(app['CFBundleShortVersionString'], version)
        self.assertEqual(app['CFBundleIdentifier'], 'jp.nivrelune.app')
        self.assertRegex(app['CFBundleVersion'], r'^\d+$')
        self.assertEqual(driver['CFBundleIdentifier'], 'jp.nivrelune.driver')
        self.assertEqual(driver['CFBundleShortVersionString'], '1.2.0')
        self.assertEqual(driver['CFBundleVersion'], '4')
        self.assertNotIn('SUPublicEDKey', app)
        self.assertEqual(app['SUFeedURL'],
                         'https://github.com/ymuichiro/nivrelune/releases/latest/download/appcast.xml')
        for setting in ('SURequireSignedFeed', 'SURequireFeedBundleIdentifier',
                        'SUVerifyUpdateBeforeExtraction'):
            self.assertIs(app[setting], True)
        for setting in ('SUAllowsKeyRotationBeforeExtraction', 'SUEnableSystemProfiling'):
            self.assertIs(app[setting], False)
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
        self.assertNotIn('id-token: write', release)
        self.assertEqual(release.count('contents: write'), 1)
        signer = release.split('\n  sign:')[1].split('\n  draft:')[0]
        self.assertNotIn('contents: write', signer)
        self.assertIn('refs/heads/main', signer)
        self.assertNotIn('bash build.sh', signer)
        self.assertIn('--draft --verify-tag', release)
        self.assertNotIn('--target', release)
        self.assertNotRegex(ci, r'(?m)^  (?:pull_request|push:\n    branches):')
        self.assertEqual(release.count('/commits/refs/tags/$RELEASE_TAG'), 3)

    def test_release_secrets_are_scoped(self) -> None:
        release = (ROOT/'.github/workflows/release.yml').read_text()
        signer = release.split('\n  sign:')[1].split('\n  draft:')[0]
        step = signer.split('- name: Validate, sign, notarize, staple and verify\n', 1)[1]
        step = step.split('      - uses:', 1)[0]
        for name in (*sign.APPLE_SECRETS.values(), 'SPARKLE_PRIVATE_ED_KEY'):
            reference = '${{ secrets.'+name+' }}'
            self.assertEqual(release.count(reference), 1)
            self.assertIn(name+': '+reference, step)
        self.assertEqual(release.count('${{ secrets.SPARKLE_PUBLIC_ED_KEY }}'), 3)
        self.assertNotIn('secrets.', release.split('\n  draft:')[1])
        self.assertNotIn('AZURE_', release)

    def test_signed_draft_verification_is_isolated_from_draft_access(self) -> None:
        workflow = (ROOT/'.github/workflows/verify-signed-draft.yml').read_text()
        before, after = workflow.split('\n  verify:')[0], workflow.split('\n  reconfirm:')[1]
        verifier = workflow.split('\n  verify:')[1].split('\n  reconfirm:')[0]
        self.assertIn('contents: read', verifier)
        self.assertNotRegex(verifier, r'(?m)^\s+\S+: write$')
        self.assertNotIn('actions/checkout', before+after)
        self.assertNotIn('Scripts/', before+after)
        self.assertNotIn('secrets.', before+after)
        self.assertEqual(workflow.count('contents: write'), 2)
        self.assertNotIn('gh release create', workflow)
        self.assertNotIn('gh release edit', workflow)
        self.assertEqual(re.findall(r'secrets\.(\w+)', workflow), ['SPARKLE_PUBLIC_ED_KEY'])
        self.assertEqual(workflow.count('/commits/refs/tags/$RELEASE_TAG'), 2)
        self.assertEqual(workflow.count('/commits/refs/heads/main'), 2)
        self.assertEqual(workflow.count(".isDraft')\" == true"), 2)
        self.assertIn('diff -qr "$RUNNER_TEMP/signed-draft" "$RUNNER_TEMP/recheck"', workflow)
        self.assertIn('VERIFIED_MANIFEST_SHA: ${{ needs.verify.outputs.manifest_sha }}', after)
        self.assertIn('sha256sum --check --strict', after)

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

    def test_complete_signed_release_manifest(self) -> None:
        release = (ROOT/'.github/workflows/release.yml').read_text()
        script = textwrap.dedent(release.split("python3 - \"$VERSION\" <<'PY'\n", 1)[1].split("\n          PY", 1)[0])
        version = (ROOT/'VERSION').read_text().strip()
        names = [f'Nivrelune-{version}-driver-5-release.{suffix}' for suffix in ('pkg', 'zip')]
        names += ['appcast.xml', 'appcast-driver-4.xml', 'appcast-driver-5.xml']
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in names:
                (root/name).write_bytes(b'test')
            sums = root/'SHA256SUMS'
            for entries, valid in ((names, True), (names[:-1], False), (names + [names[0]], False),
                                   (names + ['hidden'], False), (names + ['../escape'], False)):
                with self.subTest(entries=entries):
                    sums.write_text(''.join(f'{"0"*64}  {entry}\n' for entry in entries))
                    result = subprocess.run([sys.executable, '-c', script, version], cwd=root,
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    self.assertEqual(result.returncode == 0, valid)
            (root/'unexpected.txt').write_text('extra')
            sums.write_text(''.join(f'{"0"*64}  {entry}\n' for entry in names))
            result = subprocess.run([sys.executable, '-c', script, version], cwd=root,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.assertNotEqual(result.returncode, 0)

    def test_team_match(self):
        team = 'T'*10
        name = 'Developer ID '+'Application: Local ('+team+')'
        names = '1) "'+name+'"'
        self.assertEqual(sign.identity(names, 'Application', team), name)
        for invalid in ('', names+names, names.lower()):
            with self.assertRaises(ValueError):
                sign.identity(invalid, 'Application', team)

    def test_masked_environment(self):
        private_names = (*sign.APPLE_SECRETS.values(), 'SPARKLE_PRIVATE_ED_KEY',
                         'GITHUB_TOKEN', 'APP_SIGN_ID', 'DYLD_INSERT_LIBRARIES')
        with patch.dict(os.environ, dict.fromkeys(private_names, 'sensitive')):
            self.assertNotIn('sensitive', sign.clean_env().values())

    def test_apple_secrets_are_consumed_from_environment(self) -> None:
        cfg = {name: 'fixture-for-'+key for key, name in sign.APPLE_SECRETS.items()}
        with patch.dict(os.environ, cfg, clear=True):
            state = sign.apple_credentials()
            self.assertEqual(state, {key: cfg[name] for key, name in sign.APPLE_SECRETS.items()})
            for name in cfg:
                self.assertNotIn(name, os.environ)
        for missing in cfg:
            with self.subTest(missing=missing), patch.dict(os.environ, dict(cfg, **{missing: ''}), clear=True):
                with self.assertRaises(ValueError):
                    sign.apple_credentials()

    def test_signing_preflight_and_private_key_scope(self) -> None:
        public = base64.b64encode(bytes(range(32))).decode()
        private = base64.b64encode(bytes(32)).decode()
        cfg = dict.fromkeys(sign.APPLE_SECRETS.values(), 'fixture')
        cfg.update(GITHUB_ACTIONS='true', GITHUB_EVENT_NAME='workflow_dispatch',
                   GITHUB_REF='refs/heads/main', APPLE_TEAM_ID='Z'*10, PAYLOAD_SHA256='0'*64,
                   SPARKLE_PUBLIC_KEY=public, SPARKLE_PRIVATE_ED_KEY=private)
        for name, invalid in (('SPARKLE_PUBLIC_KEY', ''), ('SPARKLE_PRIVATE_ED_KEY', ''),
                              ('SPARKLE_PRIVATE_ED_KEY', 'invalid'), ('APPLE_NOTARY_KEY_ID', '')):
            with self.subTest(name=name, invalid=invalid), patch.dict(os.environ, dict(cfg, **{name: invalid})), \
                    patch.object(sign.sys, 'platform', 'darwin'), patch.object(sign.subprocess, 'run') as run:
                with self.assertRaises(ValueError):
                    sign.main()
                run.assert_not_called()

        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, dict(cfg, RUNNER_TEMP=temp)), \
                patch.object(sign.sys, 'platform', 'darwin'), patch.object(sign.os, 'umask'), \
                patch.object(sign.subprocess, 'run') as run, patch.object(sign, 'sign') as signer:
            def fail(directory: Path, state: dict[str, str], team: str, digest: str,
                     sparkle_private_key: str) -> None:
                self.assertEqual(sparkle_private_key, private)
                self.assertNotIn('SPARKLE_PRIVATE_ED_KEY', os.environ)
                self.assertNotIn(private, run.call_args.kwargs['env'].values())
                (directory/'fixture').write_text('temporary')
                raise RuntimeError('fixture signing failure')

            signer.side_effect = fail
            with self.assertRaises(RuntimeError):
                sign.main()
            self.assertEqual(list(Path(temp).iterdir()), [])

    def test_keychain_cleanup_on_failure(self):
        fake = {name: 'Z'*10 for name in sign.APPLE_SECRETS}
        fake['notary-issuer-id'] = '00000000-0000-0000-0000-000000000002'
        fake['notary-key'] = base64.b64encode(b'-----BEGIN '+b'PRIVATE KEY-----').decode()
        fake['app-p12'] = base64.b64encode(b'test').decode()
        private = base64.b64encode(bytes(32)).decode()

        def run(*args):
            if args[0] == 'import':
                raise subprocess.CalledProcessError(1, ['import'])
            return '"original"'

        with tempfile.TemporaryDirectory() as tmp, patch.object(sign, 'security', side_effect=run) as mock:
            with self.assertRaises(subprocess.CalledProcessError):
                sign.sign(Path(tmp), fake, 'Z'*10, '0'*64, private)
            key_path = Path(tmp)/'sparkle.key'
            self.assertEqual(key_path.read_text(), private)
            self.assertEqual(key_path.stat().st_mode & 0o777, 0o600)
            self.assertNotIn(private, str(mock.call_args_list))
            self.assertEqual(mock.call_args_list[-2].args[-1], 'original')
            self.assertEqual(mock.call_args_list[-1].args[0], 'delete-keychain')

    def test_sparkle_private_key_is_passed_as_file(self) -> None:
        fake = {name: 'Z'*10 for name in sign.APPLE_SECRETS}
        fake['notary-issuer-id'] = '00000000-0000-0000-0000-000000000002'
        fake['notary-key'] = base64.b64encode(b'-----BEGIN '+b'PRIVATE KEY-----').decode()
        fake['app-p12'] = fake['installer-p12'] = base64.b64encode(b'test').decode()
        private = base64.b64encode(bytes(32)).decode()
        team = 'Z'*10

        def security(*args: object) -> str:
            if args[0] == 'find-identity':
                return '\n'.join(f'"Developer ID {kind}: Fixture ({team})"'
                                 for kind in ('Application', 'Installer'))
            return '"original"'

        with tempfile.TemporaryDirectory() as tmp, patch.object(sign, 'security', side_effect=security), \
                patch.object(sign.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
            sign.sign(Path(tmp), fake, team, '0'*64, private)
            self.assertEqual(run.call_count, 2)
            for call in run.call_args_list:
                self.assertNotIn(private, str(call.args))
                env = call.kwargs['env']
                self.assertNotIn(private, env.values())
                key = Path(env['SPARKLE_PRIVATE_KEY_FILE'])
                self.assertEqual(key.read_text(), private)
                self.assertEqual(key.stat().st_mode & 0o777, 0o600)

    def test_sparkle_security_defaults(self) -> None:
        info = plistlib.loads((ROOT/'App/Info.plist').read_bytes())
        for name in ('SURequireSignedFeed', 'SURequireFeedBundleIdentifier',
                     'SUVerifyUpdateBeforeExtraction'):
            self.assertIs(info[name], True)
        self.assertIs(info['SUAllowsKeyRotationBeforeExtraction'], False)
        self.assertEqual(info['SUSignedFeedFailureExpirationInterval'], 0)

    def test_sparkle_public_key_configuration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'Info.plist'
            path.write_bytes((ROOT/'App/Info.plist').read_bytes())
            with patch.dict(os.environ, {'SPARKLE_PUBLIC_KEY': ''}):
                payload.configure_plist(path, False)
                payload.verify_plist(path, False)
                with self.assertRaises(ValueError):
                    payload.configure_plist(path, True)
                with self.assertRaises(ValueError):
                    payload.verify_plist(path, True)
            with patch.dict(os.environ, {'SPARKLE_PUBLIC_KEY': 'invalid'}):
                with self.assertRaises(ValueError):
                    payload.configure_plist(path, True)
            public = base64.b64encode(bytes(range(32))).decode()
            with patch.dict(os.environ, {'SPARKLE_PUBLIC_KEY': public}):
                payload.configure_plist(path, True)
                self.assertEqual(plistlib.loads(path.read_bytes())['SUPublicEDKey'], public)
                payload.verify_plist(path, True)

    def test_release_stops_before_apple_signing_if_sparkle_key_check_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp).resolve()
            root = repo/'build/run.synthetic/root'
            root.mkdir(parents=True)
            (repo/'Packaging').mkdir()
            (repo/'Scripts').mkdir()
            (repo/'bin').mkdir()
            (repo/'VERSION').write_text('1.2.1\n')
            shutil.copyfile(ROOT/'Packaging/package.sh', repo/'Packaging/package.sh')
            (repo/'Scripts/update-release.sh').write_text('[[ "$2" == --check-key ]] || exit 3\n'
                                                         'echo preflight\nexit 1\n')
            for tool, command in (('python3', 'exit 0'), ('codesign', 'echo unexpected-signing; exit 4')):
                path = repo/'bin'/tool
                path.write_text('#!/bin/bash\n'+command+'\n')
                path.chmod(0o700)
            result = subprocess.run(['/bin/bash', repo/'Packaging/package.sh', 'release', root],
                                    cwd=repo, env=dict(os.environ, PATH=f'{repo}/bin:/usr/bin:/bin',
                                                       APP_SIGN_ID='fixture', INSTALLER_SIGN_ID='fixture',
                                                       APPLE_TEAM_ID='Z'*10, NOTARY_KEY='', NOTARY_PROFILE='fixture',
                                                       GITHUB_ACTIONS=''), capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, 'preflight\n')

    @patch.dict(os.environ, {"SPARKLE_PUBLIC_KEY": ""})
    def test_payload_substitution(self):
        data = b'fixture'
        digest = hashlib.sha256(data).hexdigest()
        lock = {k: digest for k in payload.locked()}
        spark = {'Sparkle.framework/Versions/B/Sparkle': ('X', digest),
                 'Sparkle.framework/Versions/Current': ('L', 'B'),
                 'Sparkle.framework/Sparkle': ('L', 'Versions/Current/Sparkle'),
                 'LICENSE': ('F', digest)}
        with tempfile.TemporaryDirectory() as tmp, patch.object(payload, 'locked', return_value=lock), \
                patch.object(payload.sparkle, 'locked', return_value=spark), \
                patch.dict(os.environ, {'SPARKLE_PUBLIC_KEY': ''}):
            root = Path(tmp)
            items = dict.fromkeys(payload.BIN, data)
            spark_files, spark_links, _ = payload.sparkle.layout(payload.APP)
            items.update(dict.fromkeys(spark_files, data))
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
            for name, target in spark_links.items():
                (root/name).symlink_to(target)
            approved = payload.validate(root, normalize=True, local=True)
            link = root/next(iter(spark_links))
            target = link.readlink()
            link.unlink()
            link.symlink_to('..')
            with self.assertRaises(ValueError):
                payload.validate(root, local=True)
            link.unlink()
            link.symlink_to(target)
            self.assertEqual(payload.validate(root, local=True), approved)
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
