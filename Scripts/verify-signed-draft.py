"""Verify the exact signed assets of a manually uploaded release draft."""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'Updates'))
import appcast


def verify_manifest(directory: Path, names: set[str]) -> None:
    entries = list(directory.iterdir())
    appcast.require({entry.name for entry in entries} == names | {'SHA256SUMS'} and
                    all(entry.is_file() and not entry.is_symlink() for entry in entries),
                    'unexpected, missing or unsafe release files')
    seen: set[str] = set()
    for line in (directory/'SHA256SUMS').read_text().splitlines():
        match = re.fullmatch(r'([a-f0-9]{64})  ([A-Za-z0-9._-]+)', line)
        appcast.require(match is not None, 'invalid checksum entry')
        assert match is not None
        digest, name = match.groups()
        appcast.require(name in names and name not in seen, 'unexpected or duplicate checksum entry')
        appcast.require(hashlib.sha256((directory/name).read_bytes()).hexdigest() == digest,
                        'release asset checksum mismatch')
        seen.add(name)
    appcast.require(seen == names, 'incomplete release manifest')


def verify_feeds(directory: Path, app: dict[str, Any], tag: str, repository: str,
                 feeds: dict[str, Path]) -> None:
    verification: list[tuple[Path, str, int]] = []
    for name, asset in feeds.items():
        feed = directory/name
        signature, length = appcast.feed_signature(feed)
        verification.append((feed, signature, length))
        rss = ET.parse(feed).getroot()
        enclosure = rss.find('channel/item/enclosure')
        published = rss.findtext('channel/item/pubDate')
        appcast.require(enclosure is not None and bool(published), 'missing feed enclosure or publication date')
        assert enclosure is not None and published is not None
        asset_signature = enclosure.attrib.get(appcast.sparkle_element('edSignature'), '')
        appcast.require(appcast.valid_base64(asset_signature, 64), 'invalid enclosure signature')
        size = asset.stat().st_size
        expected = appcast.make_feed(app, repository, tag, asset, (asset_signature, size), 'arm64', published)
        appcast.require(ET.tostring(rss) == ET.tostring(ET.fromstring(expected)), 'feed metadata or URL mismatch')
        verification.append((asset, asset_signature, size))
    appcast.verify_published_key(app['SUPublicEDKey'], verification)


def app_cdhash(path: Path, team: str) -> str:
    requirement = ('anchor apple generic and certificate leaf[subject.OU] = "'+team+'" '
                   'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    appcast.run('/usr/bin/codesign', '--verify', '--strict', '--deep', '-R='+requirement, path)
    output = subprocess.run(['/usr/bin/codesign', '-dv', '--verbose=4', path],
                            capture_output=True, text=True, check=True).stderr
    match = re.search(r'(?m)^CDHash=([a-f0-9]+)$', output)
    appcast.require(match is not None, 'missing app code signature hash')
    assert match is not None
    return match.group(1)


def verify(directory: Path, tag: str, team: str, public_key: str) -> None:
    appcast.require(re.fullmatch(r'[A-Z0-9]{10}', team) is not None, 'invalid Apple Team ID')
    app = appcast.read_plist(ROOT/'App/Info.plist')
    driver = appcast.read_plist(ROOT/'Driver/Info.plist')
    app['SUPublicEDKey'] = public_key
    version = (ROOT/'VERSION').read_text().strip()
    appcast.require(tag == 'v'+version, 'tag must match VERSION')
    repository = 'ymuichiro/nivrelune'
    current_driver = appcast.validate_metadata(app, driver, tag, repository, 4)
    assert current_driver is not None
    pkg = directory/f'Nivrelune-{version}-driver-{current_driver}-release.pkg'
    archive = pkg.with_suffix('.zip')
    feeds = appcast.feed_assets(archive, pkg, 4, current_driver)
    verify_manifest(directory, {pkg.name, archive.name, *feeds})
    verify_feeds(directory, app, tag, repository, feeds)
    appcast.run('/bin/bash', ROOT/'Tests/check-mac.sh', pkg, 'release')
    with tempfile.TemporaryDirectory(prefix='verify-release-') as temp:
        work = Path(temp)
        appcast.verify_app_archive(archive, app, work)
        appcast.verify_install_package(pkg, app, driver, work)
        zip_app = work/'zip/Nivrelune.app'
        pkg_app = work/'pkg/NivreluneCore.pkg/Payload/Applications/Nivrelune.app'
        appcast.require(app_cdhash(zip_app, team) == app_cdhash(pkg_app, team),
                        'package and archive contain different signed apps')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--tag', required=True)
    args = parser.parse_args()
    try:
        verify(args.directory, args.tag, os.environ['APPLE_TEAM_ID'], os.environ['SPARKLE_PUBLIC_KEY'])
    except (ValueError, OSError, KeyError, ET.ParseError, subprocess.SubprocessError):
        sys.exit('Signed draft validation failed.')
    print('PASS signed draft: checksums, Sparkle feed and asset signatures, Apple signatures, notarization and metadata')
