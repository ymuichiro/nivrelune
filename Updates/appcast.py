"""Build signed Sparkle 2.11 feeds for the exact files destined for GitHub Releases."""
from __future__ import annotations

import argparse
import base64
from datetime import datetime, timezone
from email.utils import format_datetime
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from typing import Any, Sequence
from urllib.parse import quote
import xml.etree.ElementTree as ET
import zipfile

NS = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', NS)
VERSION = r'[0-9]+\.[0-9]+\.[0-9]+'
BUILD = r'[1-9][0-9]*'
FEED_SIGNATURE = re.compile(rb'<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/=]+)\nlength: ([0-9]+)\n-->\n\Z')


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def run(*args: str | Path) -> str:
    # Sparkle may include malformed private-key data in diagnostics. Suppress them.
    result = subprocess.run([str(arg) for arg in args], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    require(result.returncode == 0, f'{Path(args[0]).name} failed')
    return result.stdout


def valid_base64(value: Any, size: int) -> bool:
    if not isinstance(value, str):
        return False
    try:
        decoded = base64.b64decode(value, validate=True)
        return len(decoded) == size and base64.b64encode(decoded).decode() == value
    except ValueError:
        return False


def read_plist(path: Path) -> dict[str, Any]:
    with path.open('rb') as stream:
        value = plistlib.load(stream)
    require(isinstance(value, dict), 'invalid bundle property list')
    return value


def validate_metadata(app: dict[str, Any], driver: dict[str, Any] | None,
                      tag: str, repository: str, first_driver: int) -> int | None:
    require(bool(re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repository)), 'invalid GitHub repository')
    require(all(part not in ('.', '..') for part in repository.split('/')), 'invalid GitHub repository')
    require(bool(re.fullmatch('v' + VERSION, tag)), 'invalid release tag')
    require(app.get('CFBundleShortVersionString') == tag[1:], 'tag must match app version')
    require(isinstance(app.get('CFBundleVersion'), str) and
            bool(re.fullmatch(BUILD, app['CFBundleVersion'])), 'invalid app build number')
    require(isinstance(app.get('CFBundleIdentifier'), str) and
            bool(re.fullmatch(r'[A-Za-z0-9.-]+', app['CFBundleIdentifier'])), 'invalid app bundle identifier')
    require(isinstance(app.get('LSMinimumSystemVersion'), str) and
            bool(re.fullmatch(r'[0-9]+\.[0-9]+(?:\.[0-9]+)?', app['LSMinimumSystemVersion'])),
            'invalid minimum system version')
    require(valid_base64(app.get('SUPublicEDKey'), 32), 'invalid or missing Sparkle public key')
    require(app.get('SURequireSignedFeed') is True, 'SURequireSignedFeed must be enabled')
    require(app.get('SURequireFeedBundleIdentifier') is True, 'SURequireFeedBundleIdentifier must be enabled')
    feed_url = f'https://github.com/{repository}/releases/latest/download/appcast.xml'
    require(app.get('SUFeedURL') == feed_url, 'SUFeedURL must match the stable appcast URL')
    if driver is None:
        return None
    require(isinstance(driver.get('CFBundleVersion'), str) and
            bool(re.fullmatch(BUILD, driver['CFBundleVersion'])), 'invalid driver build number')
    require(isinstance(driver.get('CFBundleIdentifier'), str) and driver['CFBundleIdentifier'] != app['CFBundleIdentifier'],
            'invalid driver bundle identifier')
    require(app.get('SUAllowsPackageUpdates') is not False, 'package updates disabled by app')
    current_driver = int(driver['CFBundleVersion'])
    require(0 < first_driver <= current_driver, 'first driver version exceeds current driver version')
    return current_driver


def validate_asset(path: Path, suffix: str) -> None:
    require(path.is_file() and not path.is_symlink() and path.suffix == suffix and path.stat().st_size > 0,
            f'invalid {suffix} artifact')
    require(bool(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', path.name)), 'invalid release asset name')


def verify_app_archive(path: Path, app: dict[str, Any], work: Path) -> None:
    with zipfile.ZipFile(path) as archive:
        members = archive.namelist()
        require(len(set(members)) == len(members), 'duplicate ZIP entry')
        for member in members:
            item = PurePosixPath(member)
            require(not item.is_absolute() and '..' not in item.parts and
                    bool(item.parts), 'unsafe ZIP entry')
            require(item.parts[0].endswith('.app') or item.parts[0] == '__MACOSX', 'ZIP must contain only the app')
        roots = {PurePosixPath(name).parts[0] for name in members} - {'__MACOSX'}
        require(len(roots) == 1, 'ZIP must contain a single top-level app')
        info_paths = [name for name in members if len(PurePosixPath(name).parts) == 3 and
                      name.endswith('.app/Contents/Info.plist')]
        require(len(info_paths) == 1, 'ZIP must contain a single top-level app')
        require(plistlib.loads(archive.read(info_paths[0])) == app, 'ZIP app metadata mismatch')
    directory = work / 'zip'
    run('/usr/bin/ditto', '-x', '-k', path, directory)
    bundle = directory / PurePosixPath(info_paths[0]).parts[0]
    run('/usr/bin/codesign', '--verify', '--strict', '--deep', bundle)
    run('/usr/bin/xcrun', 'stapler', 'validate', bundle)
    run('/usr/sbin/spctl', '-a', '-t', 'execute', bundle)


def verify_install_package(path: Path, app: dict[str, Any], driver: dict[str, Any], work: Path) -> None:
    signature = run('/usr/sbin/pkgutil', '--check-signature', path)
    require('Developer ID Installer:' in signature, 'installer must use Developer ID')
    run('/usr/bin/xcrun', 'stapler', 'validate', path)
    run('/usr/sbin/spctl', '-a', '-t', 'install', path)
    expanded = work / 'pkg'
    run('/usr/sbin/pkgutil', '--expand-full', path, expanded)
    payloads = list(expanded.rglob('Payload'))
    require(bool(payloads), 'installer has no payload')
    app_matches: list[Path] = []
    driver_matches: list[Path] = []
    for payload in payloads:
        if not payload.is_dir():
            continue
        for info in payload.rglob('Contents/Info.plist'):
            bundle = info.parent.parent
            if bundle.suffix not in ('.app', '.driver'):
                continue
            metadata = read_plist(info)
            if metadata.get('CFBundleIdentifier') == app['CFBundleIdentifier']:
                require(bundle.suffix == '.app' and metadata == app, 'installer app metadata mismatch')
                package_info = ET.parse(payload.parent / 'PackageInfo').getroot()
                require(package_info.get('version') == app['CFBundleShortVersionString'], 'installer package version mismatch')
                app_matches.append(bundle)
            elif metadata.get('CFBundleIdentifier') == driver['CFBundleIdentifier']:
                require(bundle.suffix == '.driver' and metadata == driver, 'installer driver metadata mismatch')
                driver_matches.append(bundle)
    require(len(app_matches) == 1 and len(driver_matches) == 1, 'installer app or driver missing or duplicated')
    for bundle in app_matches + driver_matches:
        run('/usr/bin/codesign', '--verify', '--strict', '--deep', bundle)


def sign_asset(path: Path, command: Sequence[str | Path]) -> tuple[str, int]:
    signature = run(*command, '-p', path).strip()
    require(valid_base64(signature, 64), 'invalid Sparkle artifact signature')
    run(*command, '--verify', path, signature)
    return signature, path.stat().st_size


def signing_command(app: dict[str, Any], sparkle_bin: Path,
                    private_key_file: Path | None) -> list[str | Path]:
    command: list[str | Path] = [sparkle_bin / 'sign_update']
    if private_key_file is not None:
        info = private_key_file.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and
                not info.st_mode & 0o077 and info.st_nlink == 1,
                'private key must be a regular file readable only by its owner')
        command.extend(['--ed-key-file', private_key_file])
    else:
        account = app.get('CFBundleIdentifier')
        require(isinstance(account, str) and bool(re.fullmatch(r'[A-Za-z0-9.-]+', account)),
                'invalid bundle identifier for Sparkle Keychain account')
        command.extend(['--account', account])
    return command


def sparkle_element(name: str) -> str:
    return f'{{{NS}}}{name}'


def make_feed(app: dict[str, Any], repository: str, tag: str, asset: Path,
              signature: tuple[str, int], hardware: str | None, published: str) -> bytes:
    base = f'https://github.com/{repository}/releases'
    product_name = app.get('CFBundleDisplayName') or app.get('CFBundleName') or app['CFBundleIdentifier']
    rss = ET.Element('rss', {'version': '2.0'})
    channel = ET.SubElement(rss, 'channel')
    ET.SubElement(channel, 'title').text = str(product_name)
    ET.SubElement(channel, 'link').text = base
    ET.SubElement(channel, 'description').text = f'{product_name} update'
    ET.SubElement(channel, sparkle_element('bundleIdentifier')).text = app['CFBundleIdentifier']
    item = ET.SubElement(channel, 'item')
    ET.SubElement(item, 'title').text = tag[1:]
    ET.SubElement(item, 'pubDate').text = published
    ET.SubElement(item, sparkle_element('version')).text = app['CFBundleVersion']
    ET.SubElement(item, sparkle_element('shortVersionString')).text = app['CFBundleShortVersionString']
    ET.SubElement(item, sparkle_element('minimumSystemVersion')).text = app['LSMinimumSystemVersion']
    if hardware:
        ET.SubElement(item, sparkle_element('hardwareRequirements')).text = hardware
    attrs = {'url': f'{base}/download/{tag}/{quote(asset.name)}',
             sparkle_element('edSignature'): signature[0], 'length': str(signature[1]),
             'type': 'application/octet-stream'}
    if asset.suffix == '.pkg':
        attrs[sparkle_element('installationType')] = 'package'
    ET.SubElement(item, 'enclosure', attrs)
    ET.indent(rss)
    return ET.tostring(rss, encoding='utf-8', xml_declaration=True) + b'\n'


def feed_signature(path: Path) -> tuple[str, int]:
    content = path.read_bytes()
    marker = FEED_SIGNATURE.search(content)
    require(marker is not None, 'missing Sparkle feed signature')
    assert marker is not None
    signature, length = marker.group(1).decode(), int(marker.group(2))
    require(valid_base64(signature, 64) and marker.start() == length, 'invalid Sparkle feed signature metadata')
    # Confirm that the signature trailer did not make the XML unreadable.
    ET.fromstring(content)
    return signature, length


def verify_published_key(public_key: str, files: Sequence[tuple[Path, str, int]]) -> None:
    # sign_update --verify uses the selected private key. Independently verify each
    # archive and feed with the actual public key embedded in the distributed app.
    source = '''import Foundation
import CryptoKit
let args = Array(CommandLine.arguments.dropFirst())
let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[0])!)
for index in stride(from: 1, to: args.count, by: 3) {
    let data = try Data(contentsOf: URL(fileURLWithPath: args[index]), options: .mappedIfSafe)
    guard let signature = Data(base64Encoded: args[index + 1]),
          let length = Int(args[index + 2]), length > 0, length <= data.count,
          publicKey.isValidSignature(signature, for: data.prefix(length)) else {
        exit(1)
    }
}
'''
    inputs: list[str | Path] = [public_key]
    for path, signature, length in files:
        inputs.extend([path, signature, str(length)])
    with tempfile.TemporaryDirectory(prefix='verify-feed-') as temp:
        script = Path(temp) / 'Verify.swift'
        script.write_text(source)
        run('/usr/bin/swift', script, *inputs)


def verify_signing_key(app: dict[str, Any], sparkle_bin: Path, private_key_file: Path | None) -> None:
    public_key = app.get('SUPublicEDKey')
    require(valid_base64(public_key, 32), 'invalid or missing Sparkle public key')
    command = signing_command(app, sparkle_bin, private_key_file)
    with tempfile.TemporaryDirectory(prefix='sparkle-key-check-') as temp:
        challenge = Path(temp) / 'challenge.zip'
        challenge.write_bytes(os.urandom(32))
        signature, length = sign_asset(challenge, command)
        try:
            verify_published_key(public_key, [(challenge, signature, length)])
        except ValueError:
            raise ValueError('Sparkle signing key failed verification against the app public key') from None


def feed_assets(zip_path: Path, pkg_path: Path | None, first_driver: int,
                current_driver: int | None) -> dict[str, Path]:
    if current_driver is None:
        return {'appcast.xml': zip_path}
    assert pkg_path is not None
    feeds = {'appcast.xml': pkg_path}
    for number in range(first_driver, current_driver + 1):
        feeds[f'appcast-driver-{number}.xml'] = zip_path if number == current_driver else pkg_path
    return feeds


def build(args: argparse.Namespace) -> None:
    app = read_plist(args.app_plist)
    driver = read_plist(args.driver_plist) if args.driver_plist else None
    current_driver = validate_metadata(app, driver, args.tag, args.repo, args.first_driver_version)
    require((args.pkg is None) == (driver is None), 'pkg and driver plist must be provided together')
    validate_asset(args.zip, '.zip')
    if current_driver is not None:
        require(args.zip.name.endswith(f'-driver-{current_driver}-release.zip'),
                'ZIP filename must identify its compatible driver build')
    if args.pkg:
        validate_asset(args.pkg, '.pkg')
        require(args.pkg.name.endswith(f'-driver-{current_driver}-release.pkg'),
                'PKG filename must identify its target driver build')
    command = signing_command(app, args.sparkle_bin, args.private_key_file)
    args.output_dir.mkdir(parents=True, exist_ok=True)
    names = feed_assets(args.zip, args.pkg, args.first_driver_version, current_driver)
    require(not any(args.output_dir.glob('appcast*.xml')), 'output directory already contains appcasts')
    with tempfile.TemporaryDirectory(prefix='.appcast-', dir=args.output_dir) as temp:
        work = Path(temp)
        verify_app_archive(args.zip, app, work)
        if args.pkg and driver:
            verify_install_package(args.pkg, app, driver, work)
        signatures = {asset: sign_asset(asset, command) for asset in set(names.values())}
        verification = [(asset, signature, length) for asset, (signature, length) in signatures.items()]
        published = format_datetime(datetime.now(timezone.utc))
        for name, asset in names.items():
            feed = work / name
            feed.write_bytes(make_feed(app, args.repo, args.tag, asset, signatures[asset], args.hardware_requirements, published))
            run(*command, feed)
            run(*command, '--verify', feed)
            signature, length = feed_signature(feed)
            verification.append((feed, signature, length))
        verify_published_key(app['SUPublicEDKey'], verification)
        created: list[Path] = []
        try:
            for name in names:
                destination = args.output_dir / name
                os.link(work / name, destination)
                created.append(destination)
        except OSError:
            for destination in created:
                destination.unlink()
            raise


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check-key', action='store_true', help='Check the signing key against the embedded app public key')
    parser.add_argument('--repo', help='GitHub OWNER/REPO')
    parser.add_argument('--tag', help='Release tag vX.Y.Z')
    parser.add_argument('--app-plist', type=Path, required=True)
    parser.add_argument('--driver-plist', type=Path)
    parser.add_argument('--zip', type=Path)
    parser.add_argument('--pkg', type=Path)
    parser.add_argument('--output-dir', type=Path)
    parser.add_argument('--sparkle-bin', type=Path, default=Path('build/sparkle/bin'))
    parser.add_argument('--private-key-file', type=Path, help='Existing Sparkle private-key file; defaults to the bundle ID Keychain account')
    parser.add_argument('--first-driver-version', type=int, default=4)
    parser.add_argument('--hardware-requirements', choices=('arm64', 'none'), default='arm64')
    args = parser.parse_args()
    release_args = (args.repo, args.tag, args.zip, args.output_dir)
    if not args.check_key and not all(release_args):
        parser.error('--repo, --tag, --zip and --output-dir are required when generating feeds')
    if args.hardware_requirements == 'none':
        args.hardware_requirements = None
    try:
        if args.check_key:
            verify_signing_key(read_plist(args.app_plist), args.sparkle_bin, args.private_key_file)
            print('PASS Sparkle signing key matches the app public key')
        else:
            build(args)
    except (ValueError, OSError, subprocess.SubprocessError, plistlib.InvalidFileException,
            ET.ParseError, zipfile.BadZipFile) as error:
        sys.exit(f'Appcast generation failed: {error}')


if __name__ == '__main__':
    main()
