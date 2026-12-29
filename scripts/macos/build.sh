#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
build_dir="$root/Build/macOS"
app="$build_dir/Export/SpeedCutMac.app"
target="/Applications/SpeedCutMac.app"
source_plist="$root/SpeedCut/macOS/Info.plist"
installer="$HOME/.local/bin/install-macos-app"

if [[ -d "$target" ]]; then
  source_plist="$target/Contents/Info.plist"
fi
version="$(plutil -extract CFBundleShortVersionString raw "$source_plist")"
number="$(plutil -extract CFBundleVersion raw "$source_plist")"
IFS=. read -r major minor patch <<< "$version"
version="$major.$minor.$((patch + 1))"
number=$((number + 1))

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
options="$build_dir/ExportOptions.plist"
plutil -create xml1 "$options"
plutil -insert method -string developer-id "$options"
plutil -insert signingStyle -string automatic "$options"
xcodebuild -quiet -exportArchive -allowProvisioningUpdates \
  -archivePath "$build_dir/SpeedCutMac.xcarchive" \
  -exportPath "$build_dir/Export" -exportOptionsPlist "$options"

codesign --verify --deep --strict "$app"
built_plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$built_plist")" == com.speedcut.clipflow.mac ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$built_plist")" == "$version" ]]
[[ "$(plutil -extract CFBundleVersion raw "$built_plist")" == "$number" ]]
if [[ -e "$target" && -x "$installer" ]]; then
  "$installer" "$app" "$target"
else
  staging="$(mktemp -d /Applications/.speedcut.XXXXXX)"
  trap 'rm -rf "$staging"' EXIT
  staged="$staging/SpeedCutMac.app"
  ditto "$app" "$staged"
  if [[ -x "$installer" ]]; then
    "$installer" --check "$app" "$staged"
  else
    codesign --verify --deep --strict "$staged"
  fi
  if [[ -e "$target" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw "$source_plist")" == com.speedcut.clipflow.mac ]]
    xcrun swift - "$target" "$staged" <<'SWIFT'
import Foundation
let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
_ = try FileManager.default.replaceItemAt(urls[0], withItemAt: urls[1])
SWIFT
  else
    mv "$staged" "$target"
  fi
fi
codesign --verify --deep --strict "$target"
echo "已安装 $target $version ($number)"
