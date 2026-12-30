#!/usr/bin/env bash
set -euo pipefail
app="${1:?missing app path}"
plist="$app/Contents/Info.plist"
if [[ -L "$app" || ! -d "$app" || -L "$app/Contents" || -L "$plist" || ! -f "$plist" ]]; then
  echo "拒绝替换非应用或符号链接：$app" >&2
  exit 1
fi
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.speedcut.clipflow.mac ]] || {
  echo "应用标识不匹配：$app" >&2
  exit 1
}
codesign --verify --deep --strict -R='anchor apple generic and identifier "com.speedcut.clipflow.mac" and certificate leaf[subject.OU] = "B3ZTS6G82B"' "$app"
