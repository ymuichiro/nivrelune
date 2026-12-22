#!/bin/bash
# Exercise an actual signed handoff with both locations under a disposable root.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/Applications/Probe.app"
mkdir -p "$app/Contents/MacOS"
cat >"$work/main.swift" <<'SWIFT'
import Foundation
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
ManagedInstallation.prepare(applications: root, supportDirectory: root)
print(Bundle.main.bundleURL.path)
SWIFT
swiftc Updates/ManagedInstallation.swift "$work/main.swift" -o "$app/Contents/MacOS/Probe"
echo '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Probe</string><key>CFBundleIdentifier</key><string>local.probe</string><key>CFBundleVersion</key><string>1</string><key>CFBundlePackageType</key><string>APPL</string><key>SUPublicEDKey</key><string>fixture</string></dict></plist>' > "$app/Contents/Info.plist"
codesign -s - -f "$app"
result=$("$app/Contents/MacOS/Probe" "$work/Applications")

[[ "$result" == */local.probe/Updates/Probe.app ]]
echo corrupt >> "$result/Contents/Info.plist"
fallback=$("$app/Contents/MacOS/Probe" "$work/Applications")
[[ "$fallback" == */Applications/Probe.app ]]
echo 'PASS signed handoff and rejection after tampering'
