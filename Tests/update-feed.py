#!/usr/bin/env python3
"""Exercise feed routing and real Sparkle signatures with disposable signing keys."""
from __future__ import annotations

import argparse
import base64
import copy
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Updates'))
import appcast

draft_spec = importlib.util.spec_from_file_location('verify_signed_draft', ROOT/'Scripts/verify-signed-draft.py')
assert draft_spec is not None and draft_spec.loader is not None
draft = importlib.util.module_from_spec(draft_spec)
draft_spec.loader.exec_module(draft)


class FeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.app = {
            'CFBundleIdentifier': 'jp.nivrelune.app',
            'CFBundleShortVersionString': '1.3.0',
            'CFBundleVersion': '9',
            'CFBundleName': 'Nivrelune',
            'LSMinimumSystemVersion': '15.0',
            'SUPublicEDKey': base64.b64encode(bytes(32)).decode(),
            'SURequireSignedFeed': True,
            'SURequireFeedBundleIdentifier': True,
            'SUAllowsPackageUpdates': True,
            'SUFeedURL': 'https://github.com/ymuichiro/nivrelune/releases/latest/download/appcast.xml',
        }
        self.driver = {'CFBundleIdentifier': 'jp.nivrelune.driver', 'CFBundleVersion': '4'}
        self.repo = 'ymuichiro/nivrelune'
        self.tag = 'v1.3.0'
        self.signer = ROOT / 'build/sparkle/bin'
        self.zip_name = Path('Nivrelune-1.3.0-driver-4-release.zip')
        self.pkg_name = Path('Nivrelune-1.3.0-driver-4-release.pkg')

    def test_independent_versions_and_driver_routing(self) -> None:
        current = appcast.validate_metadata(self.app, self.driver, self.tag, self.repo, 4)
        self.assertEqual(current, 4)
        feeds = appcast.feed_assets(self.zip_name, self.pkg_name, 4, current)
        self.assertEqual(feeds, {'appcast.xml': self.pkg_name, 'appcast-driver-4.xml': self.zip_name})
        self.driver['CFBundleVersion'] = '7'
        current = appcast.validate_metadata(self.app, self.driver, self.tag, self.repo, 4)
        self.assertEqual(feeds.keys() - appcast.feed_assets(self.zip_name, self.pkg_name, 4, current).keys(), set())
        self.assertEqual(appcast.feed_assets(self.zip_name, self.pkg_name, 4, current), {
            'appcast.xml': self.pkg_name, 'appcast-driver-4.xml': self.pkg_name,
            'appcast-driver-5.xml': self.pkg_name, 'appcast-driver-6.xml': self.pkg_name,
            'appcast-driver-7.xml': self.zip_name,
        })
        self.assertEqual(appcast.feed_assets(self.zip_name, None, 4, None), {'appcast.xml': self.zip_name})

    def test_signed_draft_requires_complete_matching_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            names = {'appcast.xml', 'asset.zip', 'asset.pkg'}
            for name in names:
                (work/name).write_text(name)
            lines = [f'{hashlib.sha256((work/name).read_bytes()).hexdigest()}  {name}\n' for name in sorted(names)]
            manifest = work/'SHA256SUMS'
            manifest.write_text(''.join(lines))
            draft.verify_manifest(work, names)
            (work/'asset.pkg').write_text('altered')
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                draft.verify_manifest(work, names)
            (work/'asset.pkg').write_text('asset.pkg')
            manifest.write_text(''.join(lines + [lines[0]]))
            with self.assertRaisesRegex(ValueError, 'duplicate'):
                draft.verify_manifest(work, names)
            manifest.write_text(''.join(lines[:-1]))
            with self.assertRaisesRegex(ValueError, 'incomplete'):
                draft.verify_manifest(work, names)
            manifest.write_text(''.join(lines))
            (work/'extra').touch()
            with self.assertRaisesRegex(ValueError, 'unexpected'):
                draft.verify_manifest(work, names)

    def test_appcast_contents(self) -> None:
        signature = base64.b64encode(bytes(64)).decode()
        for asset in [self.zip_name, self.pkg_name]:
            xml = appcast.make_feed(self.app, self.repo, self.tag, asset, (signature, 42), 'arm64', 'Wed, 01 Jan 2025 00:00:00 +0000')
            root = ET.fromstring(xml)
            channel = root.find('channel')
            assert channel is not None
            ns = {'sparkle': appcast.NS}
            self.assertEqual(channel.findtext('sparkle:bundleIdentifier', namespaces=ns), 'jp.nivrelune.app')
            item = channel.find('item')
            assert item is not None
            self.assertEqual(item.findtext('sparkle:version', namespaces=ns), '9')
            self.assertEqual(item.findtext('sparkle:shortVersionString', namespaces=ns), '1.3.0')
            self.assertEqual(item.findtext('sparkle:minimumSystemVersion', namespaces=ns), '15.0')
            self.assertEqual(item.findtext('sparkle:hardwareRequirements', namespaces=ns), 'arm64')
            enclosure = item.find('enclosure')
            assert enclosure is not None
            self.assertEqual(enclosure.get('url'), f'https://github.com/{self.repo}/releases/download/{self.tag}/{asset.name}')
            self.assertEqual(enclosure.get('length'), '42')
            self.assertEqual(enclosure.get(appcast.sparkle_element('edSignature')), signature)
            self.assertEqual(enclosure.get(appcast.sparkle_element('installationType')),
                             'package' if asset.suffix == '.pkg' else None)

    def test_bad_release_metadata(self) -> None:
        defects = [('CFBundleVersion', '4.1'), ('CFBundleShortVersionString', '1.2.0'),
                   ('SUPublicEDKey', ''), ('SURequireSignedFeed', False), ('SURequireFeedBundleIdentifier', False),
                   ('SUAllowsPackageUpdates', False), ('SUFeedURL', 'https://another.example/appcast.xml')]
        for key, value in defects:
            with self.subTest(key=key):
                changed = dict(self.app, **{key: value})
                with self.assertRaises(ValueError):
                    appcast.validate_metadata(changed, self.driver, self.tag, self.repo, 4)
        with self.assertRaises(ValueError):
            appcast.validate_metadata(self.app, dict(self.driver, CFBundleVersion='3'), self.tag, self.repo, 4)
        with self.assertRaises(ValueError):
            appcast.validate_metadata(self.app, self.driver, self.tag, 'someone/other', 4)

    def test_zip_metadata_and_unsafe_entries(self) -> None:
        with tempfile.TemporaryDirectory() as temp, patch.object(appcast, 'run', return_value=''):
            work = Path(temp)
            archive = work / self.zip_name
            with zipfile.ZipFile(archive, 'w') as writer:
                writer.writestr('Nivrelune.app/Contents/Info.plist', plistlib.dumps(self.app))
            appcast.verify_app_archive(archive, self.app, work)
            with self.assertRaisesRegex(ValueError, 'metadata mismatch'):
                appcast.verify_app_archive(archive, dict(self.app, CFBundleVersion='10'), work)
            with zipfile.ZipFile(archive, 'a') as writer:
                writer.writestr('Nivrelune.app/../../escape', b'bad')
            with self.assertRaisesRegex(ValueError, 'unsafe ZIP'):
                appcast.verify_app_archive(archive, self.app, work)

    def test_pkg_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            component = work / 'pkg/Component.pkg'
            app_plist = component / 'Payload/Applications/Nivrelune.app/Contents/Info.plist'
            driver_plist = component / 'Payload/Library/Audio/Plug-Ins/HAL/Nivrelune.driver/Contents/Info.plist'
            app_plist.parent.mkdir(parents=True)
            driver_plist.parent.mkdir(parents=True)
            app_plist.write_bytes(plistlib.dumps(self.app))
            driver_plist.write_bytes(plistlib.dumps(self.driver))
            package_info = component / 'PackageInfo'
            package_info.write_text('<pkg-info version="1.3.0"/>')
            with patch.object(appcast, 'run', return_value='Developer ID Installer: test'):
                appcast.verify_install_package(work / self.pkg_name, self.app, self.driver, work)
                package_info.write_text('<pkg-info version="9.9.9"/>')
                with self.assertRaisesRegex(ValueError, 'version mismatch'):
                    appcast.verify_install_package(work / self.pkg_name, self.app, self.driver, work)
                package_info.write_text('<pkg-info version="1.3.0"/>')
                driver_plist.write_bytes(plistlib.dumps(dict(self.driver, CFBundleVersion='5')))
                with self.assertRaisesRegex(ValueError, 'driver metadata mismatch'):
                    appcast.verify_install_package(work / self.pkg_name, self.app, self.driver, work)

    @unittest.skipUnless(sys.platform == 'darwin', 'installer bridge requires macOS')
    def test_release_bridge_exports_one_verified_set(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp).resolve()
            for name in ('Scripts', 'Updates', 'Packaging'):
                (repo / name).mkdir()
            bridge = repo / 'Scripts/update-release.sh'
            shutil.copyfile(ROOT / 'Scripts/update-release.sh', bridge)
            (repo / 'VERSION').write_text('1.3.0\n')
            (repo / 'Packaging/fetch-sparkle.sh').write_text('exit 0\n')
            (repo / 'Updates/archive-app.sh').write_text('printf synthetic-zip > "$2"\n')
            # Test staging with fake Apple signing tools. Actual Sparkle signatures are tested below.
            (repo / 'Updates/appcast.py').write_text('''import pathlib, sys
if '--check-key' in sys.argv:
    args = dict(zip(sys.argv[2::2], sys.argv[3::2]))
    assert args['--app-plist'].endswith('Nivrelune.app/Contents/Info.plist')
    assert args['--private-key-file'].endswith('/dummy-key')
    sys.exit(0)
args = dict(zip(sys.argv[1::2], sys.argv[2::2]))
assert args['--repo'] == 'ymuichiro/nivrelune'
assert args['--tag'] == 'v1.3.0'
assert args['--zip'].endswith('-driver-4-release.zip')
assert args['--pkg'].endswith('-driver-4-release.pkg')
assert pathlib.Path(args['--zip']).read_bytes() == b'synthetic-zip'
assert pathlib.Path(args['--pkg']).read_bytes() == b'synthetic-pkg'
assert args['--private-key-file'].endswith('/dummy-key')
for name in ('appcast.xml', 'appcast-driver-4.xml'):
    (pathlib.Path(args['--output-dir']) / name).write_text('synthetic appcast')
''')
            out = repo / 'build/run.synthetic'
            root = out / 'root'
            app = root / 'Applications/Nivrelune.app/Contents'
            driver = root / 'Library/Audio/Plug-Ins/HAL/Nivrelune.driver/Contents'
            app.mkdir(parents=True)
            driver.mkdir(parents=True)
            (app / 'Info.plist').write_bytes(plistlib.dumps(self.app))
            (driver / 'Info.plist').write_bytes(plistlib.dumps(self.driver))
            keyfile = repo / 'dummy-key'
            keyfile.touch(mode=0o600)
            import os
            env = dict(os.environ, SPARKLE_PRIVATE_KEY_FILE=str(keyfile))
            preflight = subprocess.run(['/bin/bash', bridge, root, '--check-key'], env=env, capture_output=True, text=True)
            self.assertEqual(preflight.returncode, 0, preflight.stderr)
            self.assertFalse((out / 'publishing').exists())
            (out / 'Nivrelune-1.3.0-release.pkg').write_bytes(b'synthetic-pkg')
            result = subprocess.run(['/bin/bash', bridge, root], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            published = out / 'publishing'
            self.assertEqual({path.name for path in published.iterdir()}, {
                self.zip_name.name, self.pkg_name.name, 'appcast.xml', 'appcast-driver-4.xml', 'SHA256SUMS'})
            subprocess.run(['/usr/bin/shasum', '-a', '256', '-c', 'SHA256SUMS'], cwd=published, check=True, capture_output=True)
            result = subprocess.run(['/bin/bash', bridge, root], env=env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)

    @unittest.skipUnless((ROOT / 'build/sparkle/bin/sign_update').is_file() and sys.platform == 'darwin',
                         'Sparkle tools and macOS required')
    def test_real_sparkle_signatures(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            # CryptoKit creates a disposable Sparkle-compatible seed. Never use Keychain.
            keyfile = work / 'test.key'
            keyfile.touch(mode=0o600)
            key_source = work / 'Generate.swift'
            key_source.write_text('''import Foundation
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: false, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
''')
            self.app['SUPublicEDKey'] = subprocess.check_output(['/usr/bin/swift', key_source, keyfile], text=True).strip()
            appcast.verify_signing_key(self.app, self.signer, keyfile)
            with self.assertRaisesRegex(ValueError, 'verification against the app public key'):
                appcast.verify_signing_key(dict(self.app, SUPublicEDKey=base64.b64encode(bytes(32)).decode()), self.signer, keyfile)
            keyfile.chmod(0o644)
            with self.assertRaisesRegex(ValueError, 'readable only by its owner'):
                appcast.verify_signing_key(self.app, self.signer, keyfile)
            keyfile.chmod(0o600)
            app_plist = work / 'app.plist'
            driver_plist = work / 'driver.plist'
            self.driver['CFBundleVersion'] = '6'
            app_plist.write_bytes(plistlib.dumps(self.app))
            driver_plist.write_bytes(plistlib.dumps(self.driver))
            archive = work / 'Nivrelune-1.3.0-driver-6-release.zip'
            archive.write_bytes(b'synthetic Sparkle ZIP payload')
            package = work / 'Nivrelune-1.3.0-driver-6-release.pkg'
            package.write_bytes(b'synthetic Sparkle PKG payload')
            output = work / 'feed'
            args = argparse.Namespace(app_plist=app_plist, driver_plist=driver_plist, zip=archive, pkg=package,
                                      sparkle_bin=self.signer, output_dir=output, private_key_file=keyfile,
                                      repo=self.repo, tag=self.tag, first_driver_version=4, hardware_requirements='arm64')
            with patch.object(appcast, 'verify_app_archive'), patch.object(appcast, 'verify_install_package'):
                appcast.build(args)
                self.assertEqual({file.name for file in output.glob('*.xml')}, {
                    'appcast.xml', 'appcast-driver-4.xml', 'appcast-driver-5.xml', 'appcast-driver-6.xml'})
                feeds = appcast.feed_assets(archive, package, 4, 6)
                draft.verify_feeds(output, self.app, self.tag, self.repo, feeds)
                # Wrong tag, format routing and signed content are all rejected.
                with self.assertRaisesRegex(ValueError, 'metadata or URL mismatch'):
                    draft.verify_feeds(output, self.app, 'v1.3.1', self.repo, feeds)
                wrong = dict(feeds, **{'appcast-driver-6.xml': package})
                with self.assertRaisesRegex(ValueError, 'metadata or URL mismatch'):
                    draft.verify_feeds(output, self.app, self.tag, self.repo, wrong)
                with self.assertRaises(ValueError):
                    draft.verify_feeds(output, dict(self.app, SUPublicEDKey=base64.b64encode(bytes(32)).decode()),
                                       self.tag, self.repo, feeds)
                correct_feed = output / 'appcast-driver-6.xml'
                root = ET.parse(correct_feed)
                enclosure = root.find('channel/item/enclosure')
                assert enclosure is not None
                self.assertTrue(enclosure.attrib['url'].endswith(archive.name))
                signature = enclosure.attrib[appcast.sparkle_element('edSignature')]
                archive.write_bytes(b'tampered ZIP')
                with self.assertRaises(ValueError):
                    appcast.verify_published_key(self.app['SUPublicEDKey'], [(archive, signature, archive.stat().st_size)])
                archive.write_bytes(b'synthetic Sparkle ZIP payload')
                args.output_dir = work / 'invalid-key'
                changed = copy.copy(self.app)
                changed['SUPublicEDKey'] = base64.b64encode(bytes(32)).decode()
                app_plist.write_bytes(plistlib.dumps(changed))
                with self.assertRaises(ValueError):
                    appcast.build(args)
                self.assertEqual(list(args.output_dir.glob('*.xml')), [])
                args.zip = work / self.zip_name
                args.zip.write_bytes(archive.read_bytes())
                with self.assertRaisesRegex(ValueError, 'compatible driver build'):
                    appcast.build(args)
                args.zip = archive
                args.pkg = work / self.pkg_name
                args.pkg.write_bytes(package.read_bytes())
                with self.assertRaisesRegex(ValueError, 'target driver build'):
                    appcast.build(args)


if __name__ == '__main__':
    unittest.main()
