#!/bin/zsh
set -euo pipefail
repo_dir=${0:A:h:h}
configuration=${1:-release}
cd "$repo_dir"
version=$(tr -d '[:space:]' < "$repo_dir/VERSION")
signing_identity=${NUNCID_SIGNING_IDENTITY:--}
signing_mode=ad-hoc
if [[ "$signing_identity" != "-" ]]; then
  signing_mode=developer-id
fi
python3 "$repo_dir/scripts/release-policy.py" validate >/dev/null
python3 "$repo_dir/scripts/check-calendar-display.py"
bundle_version=$(python3 "$repo_dir/scripts/release-policy.py" field bundle_short_version)
version_scheme=$(python3 "$repo_dir/scripts/release-policy.py" field version_scheme)
release_sequence=$(python3 "$repo_dir/scripts/release-policy.py" field release_sequence)
build_number=$(git -C "$repo_dir" rev-list --count HEAD)
sdk=$("$repo_dir/scripts/select-swift-sdk.sh")
if [[ -n $sdk ]]; then
  export SDKROOT=$sdk
  print -u2 "Building with $(basename "$SDKROOT"); the default SDK needs the SwiftUI macro plugin this toolchain does not include."
fi
swift build -c "$configuration" -Xswiftc -warnings-as-errors
binary_dir=$(cd "$repo_dir" && swift build -c "$configuration" --show-bin-path)
app_dir="$repo_dir/dist/Nuncid.app"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$binary_dir/Nuncid" "$app_dir/Contents/MacOS/Nuncid"
mkdir -p "$app_dir/Contents/Frameworks"
ditto "$binary_dir/Sparkle.framework" "$app_dir/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$app_dir/Contents/MacOS/Nuncid"
cp "$repo_dir/.build/artifacts/sparkle/Sparkle/LICENSE" "$app_dir/Contents/Resources/Sparkle-LICENSE"
rm -rf "$app_dir/Contents/Resources/Brand"
# Only menu icons need standalone files. NuncidBrand reads the original from Nuncid.icns.
brand_source="$repo_dir/Sources/Nuncid/Resources/Brand"
mkdir -p "$app_dir/Contents/Resources/Brand"
cp "$brand_source"/nuncid-{menubar-18,menubar-36}.png "$app_dir/Contents/Resources/Brand/"
cp "$repo_dir/LICENSE" "$app_dir/Contents/Resources/LICENSE"
cp "$repo_dir/Sources/Nuncid/Resources/Release.json" "$app_dir/Contents/Resources/Release.json"
ditto "$repo_dir/Sources/Nuncid/Resources/VersioningBundle" "$app_dir/Contents/Resources/VersioningBundle"
chmod +x "$app_dir/Contents/MacOS/Nuncid"
icon_work=$(mktemp -d)
trap 'rm -rf "$icon_work"' EXIT
iconset="$icon_work/Nuncid.iconset"
mkdir -p "$iconset"
app_icon="$brand_source/nuncid-app-icon-1024.png"
for spec in '16 icon_16x16.png' '32 icon_16x16@2x.png' '32 icon_32x32.png' '64 icon_32x32@2x.png' '128 icon_128x128.png' '256 icon_128x128@2x.png' '256 icon_256x256.png' '512 icon_256x256@2x.png' '512 icon_512x512.png'; do
  size=${spec%% *}
  name=${spec#* }
  sips -z "$size" "$size" "$app_icon" --out "$iconset/$name" >/dev/null
done
cp "$app_icon" "$iconset/icon_512x512@2x.png"
iconutil -c icns "$iconset" -o "$app_dir/Contents/Resources/Nuncid.icns"
/usr/libexec/PlistBuddy -c 'Clear dict' "$app_dir/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :CFBundleExecutable string Nuncid' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string at.markusbarta.nuncid' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleName string Nuncid' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleDisplayName string Nuncid' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string Nuncid' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundlePackageType string APPL' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $bundle_version" "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $build_number" "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NuncidVersionScheme string $version_scheme" "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NuncidCanonicalVersion string $version" "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :NuncidReleaseChannel string stable' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NuncidReleaseSequence integer $release_sequence" "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :NSHumanReadableCopyright string Copyright © 2026 Markus Barta. Licensed under GNU AGPL v3.0.' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :LSMinimumSystemVersion string 13.0' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :LSUIElement bool true' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :NSScreenCaptureUsageDescription string Nuncid progressively reads local screen regions during an explicitly invoked exploration session to recognize ticket keys.' "$app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NuncidSigningMode string $signing_mode" "$app_dir/Contents/Info.plist"
python3 - "$repo_dir" "$app_dir/Contents/Info.plist" <<'PYCONFIG'
import base64, json, pathlib, plistlib, sys
config = json.loads((pathlib.Path(sys.argv[1]) / 'scripts/update-feed.json').read_text())
path = pathlib.Path(sys.argv[2])
plist = plistlib.loads(path.read_bytes())
key = config.get('public_ed_key')
if key:
    assert len(base64.b64decode(key, validate=True)) == 32
    plist.update(SUPublicEDKey=key, SUFeedURL=config['feed_url'],
                 SURequireSignedFeed=True, SUVerifyUpdateBeforeExtraction=True,
                 SUEnableAutomaticChecks=True, SUAutomaticallyUpdate=True,
                 SUAllowsAutomaticUpdates=True, SUSendProfileInfo=False,
                 SUEnableSystemProfiling=False, SUScheduledCheckInterval=86400)
    path.write_bytes(plistlib.dumps(plist))
PYCONFIG
if [[ "$signing_mode" == developer-id ]]; then
  sparkle="$app_dir/Contents/Frameworks/Sparkle.framework/Versions/B"
  for component in "$sparkle/XPCServices/Downloader.xpc" "$sparkle/XPCServices/Installer.xpc" "$sparkle/Updater.app" "$sparkle/Autoupdate" "$app_dir/Contents/Frameworks/Sparkle.framework"; do
    codesign --force --options runtime --timestamp --sign "$signing_identity" "$component"
  done
  codesign --force --options runtime --timestamp --sign "$signing_identity" "$app_dir"
  print -r -- "Signed with Developer ID identity: $signing_identity" >&2
else
  codesign --force --sign - \
    --requirements '=designated => identifier "at.markusbarta.nuncid"' \
    "$app_dir"
  print -r -- 'Signed locally (ad hoc); this build is not notarized.' >&2
fi
echo "$app_dir"
