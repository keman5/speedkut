#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
build_dir="$root/Build/macOS"
app="$build_dir/Export/SpeedCutMac.app"
target="/Applications/SpeedCutMac.app"
source_plist="$root/SpeedCut/macOS/Info.plist"
installer="$HOME/.local/bin/install-macos-app"

cd "$root"
xcodegen generate --spec project.yml
validate="$root/scripts/macos/validate-app.sh"
original=""
if [[ -e "$target" || -L "$target" ]]; then
  bash "$validate" "$target"
  original="$(stat -f '%d:%i:%m' "$target")"
  source_plist="$target/Contents/Info.plist"
fi
version="$(plutil -extract CFBundleShortVersionString raw "$source_plist")"
number="$(plutil -extract CFBundleVersion raw "$source_plist")"
IFS=. read -r major minor patch <<< "$version"
version="$major.$minor.$((patch + 1))"
number=$((number + 1))

if command -v go >/dev/null; then go clean -cache; fi
rm -rf "$build_dir"
mkdir -p "$build_dir"
bash "$root/scripts/codecs/build.sh" macosx "$(uname -m)"
plist="$build_dir/SpeedCutMac-Info.plist"
cp "$root/SpeedCut/macOS/Info.plist" "$plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$number" "$plist"

xcodebuild -quiet -project "$root/SpeedCut.xcodeproj" \
  -scheme SpeedCutMac -configuration Release \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$build_dir" INFOPLIST_FILE="$plist" \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$number" \
  -allowProvisioningUpdates -archivePath "$build_dir/SpeedCutMac.xcarchive" \
  ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES ENABLE_HARDENED_RUNTIME=YES archive

# Let Xcode provision the shared iCloud key-value store for Developer ID.
export_options="$build_dir/ExportOptions.plist"
plutil -create xml1 "$export_options"
plutil -insert method -string developer-id "$export_options"
plutil -insert signingStyle -string automatic "$export_options"
xcodebuild -quiet -exportArchive -allowProvisioningUpdates \
  -archivePath "$build_dir/SpeedCutMac.xcarchive" \
  -exportPath "$build_dir/Export" -exportOptionsPlist "$export_options"

bash "$validate" "$app"
codesign -dv "$app" 2>&1 | grep -E 'flags=.*runtime' >/dev/null
# Verify both the signed KVS identifier and the profile authorizing it before replacement.
codesign -d --entitlements :- "$app" > "$build_dir/signed.plist" 2>/dev/null
security cms -D -i "$app/Contents/embedded.provisionprofile" > "$build_dir/profile.plist"
python3 - "$build_dir" <<'PYTHON'
import pathlib, plistlib, sys
root = pathlib.Path(sys.argv[1])
signed = plistlib.loads((root / "signed.plist").read_bytes())
profile = plistlib.loads((root / "profile.plist").read_bytes())
key = "com.apple.developer.ubiquity-kvstore-identifier"
prefix = profile["ApplicationIdentifierPrefix"][0] + "."
expected = prefix + "com.speedcut.clipflow"
if signed.get(key) != expected or profile["Entitlements"].get(key) not in (expected, prefix + "*"):
    sys.exit("iCloud KVS entitlement or provisioning profile mismatch")
PYTHON
built_plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$built_plist")" == com.speedcut.clipflow.mac ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$built_plist")" == "$version" ]]
[[ "$(plutil -extract CFBundleVersion raw "$built_plist")" == "$number" ]]
check_destination() {
  if [[ -n "$original" ]]; then
    bash "$validate" "$target"
    [[ "$(stat -f '%d:%i:%m' "$target")" == "$original" ]]
  else
    [[ ! -e "$target" && ! -L "$target" ]]
  fi
}
if [[ -n "$original" && -x "$installer" ]]; then
  check_destination
  "$installer" "$app" "$target"
else
  staging="$(mktemp -d /Applications/.speedcut.XXXXXX)"
  trap 'rm -rf "$staging"' EXIT
  staged="$staging/SpeedCutMac.app"
  ditto "$app" "$staged"
  if [[ -x "$installer" ]]; then
    "$installer" --check "$app" "$staged"
  fi
  bash "$validate" "$staged"
  check_destination
  if [[ -n "$original" ]]; then
    xcrun swift - "$target" "$staged" <<'SWIFT'
import Foundation
let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
_ = try FileManager.default.replaceItemAt(urls[0], withItemAt: urls[1])
SWIFT
  else
    mv "$staged" "$target"
  fi
fi
bash "$validate" "$target"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$number" ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$target/Contents/Info.plist")" == "$version" ]]
if [[ -d "$root/.artifacts" && ! -L "$root/.artifacts" ]]; then rm -r -- "$root/.artifacts"; fi
echo "已安装 $target $version ($number)"
