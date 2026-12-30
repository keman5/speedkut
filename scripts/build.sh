#!/usr/bin/env bash
set -euo pipefail

# 轻剪 SpeedCut — 编译并安装到已连接的 iOS 真机
# 用法：
#   ./scripts/build.sh                       # 自动选择已连接真机，Debug 编译、安装并启动
#   ./scripts/build.sh --release             # Release 编译、安装并启动
#   ./scripts/build.sh --device "iPhone.17"  # 按设备名或 UDID 指定真机
#   ./scripts/build.sh --no-launch           # 仅安装，不自动拉起 App
#   ./scripts/build.sh --clean               # 清理后重新编译

SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"
PROJECT="$ROOT_DIR/SpeedCut.xcodeproj"
SCHEME="SpeedCut"
BUNDLE_ID="com.speedcut.clipflow"
CONFIGURATION="Debug"
TARGET_DEVICE=""
AUTO_LAUNCH=1
BUILD_ONLY=0
DERIVED_DATA="$ROOT_DIR/Build/iOSDevice"

usage() {
  cat <<EOF
用法: $(basename "$0") [选项]

选项:
  -d, --device <名称|UDID>   指定目标真机（默认自动选择已连接的真机）
  -r, --release              使用 Release 配置编译（默认 Debug）
      --no-launch            安装完成后不自动启动 App
      --build-only           仅构建 iOS 真机包
      --clean                兼容旧参数，构建前自动清理
  -h, --help                 显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--device)
      TARGET_DEVICE="${2:-}"
      shift 2
      ;;
    -r|--release)
      CONFIGURATION="Release"
      shift
      ;;
    --no-launch)
      AUTO_LAUNCH=0
      shift
      ;;
    --clean)
      shift
      ;;
    --build-only)
      BUILD_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "❌ 未知参数: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ "$BUILD_ONLY" -eq 0 ]]; then
  TMP_JSON="$(mktemp -t speedcut_devices.XXXXXX.json)"
  trap 'rm -f "$TMP_JSON"' EXIT

  echo "🔍 正在检测已连接的 iOS 真机..."
  xcrun devicectl list devices --json-output "$TMP_JSON" >/dev/null

  DEVICE_INFO="$(python3 - "$TMP_JSON" "$TARGET_DEVICE" <<'PY'
import json, sys

json_path, wanted = sys.argv[1], sys.argv[2].strip().lower()
data = json.load(open(json_path, encoding="utf-8"))
devices = data.get("result", {}).get("devices", [])

candidates = []
for dev in devices:
    hp = dev.get("hardwareProperties", {})
    dp = dev.get("deviceProperties", {})
    cp = dev.get("connectionProperties", {})
    if hp.get("reality") != "physical":
        continue
    if hp.get("platform") not in ("iOS", "iPadOS", None):
        continue
    tunnel = cp.get("tunnelState") or ""
    if tunnel == "unavailable":
        continue

    name = dp.get("name") or "Unknown iOS Device"
    udid = hp.get("udid") or ""
    ident = dev.get("identifier") or udid
    transport = cp.get("transportType") or ""
    pairing = cp.get("pairingState") or ""

    if wanted:
        if wanted not in (name.lower(), udid.lower(), ident.lower()) and wanted not in name.lower():
            continue

    score = 0
    if pairing == "paired":
        score += 100
    if transport == "wired":
        score += 50
    elif transport == "localNetwork":
        score += 20
    if tunnel == "connected":
        score += 10

    candidates.append((score, name, udid, ident, transport or tunnel))

if not candidates:
    sys.exit(1)

candidates.sort(key=lambda x: x[0], reverse=True)
_, name, udid, ident, conn = candidates[0]
print(f"{name}\t{udid}\t{ident}\t{conn}")
PY
)" || {
    echo "❌ 未找到可用的已连接 iOS 真机。" >&2
    echo "   请确认手机已通过数据线连接或处于同一局域网，并在手机上信任此电脑。" >&2
    echo "   当前设备列表：" >&2
    xcrun devicectl list devices >&2
    exit 1
  }

  IFS=$'\t' read -r DEVICE_NAME DEVICE_UDID DEVICE_ID DEVICE_CONN <<< "$DEVICE_INFO"
  echo "📱 目标设备: $DEVICE_NAME (UDID: $DEVICE_UDID, 连接: $DEVICE_CONN)"
  destination="id=$DEVICE_UDID"
else
  destination="generic/platform=iOS"
fi

(cd "$ROOT_DIR" && xcodegen generate --spec project.yml)
bash "$ROOT_DIR/scripts/preview/build.sh"
bash "$ROOT_DIR/scripts/codecs/build.sh" iphoneos arm64
plist="$ROOT_DIR/SpeedCut/Info.plist"
version_file="$ROOT_DIR/Build/SpeedCut-last.plist"
last="$version_file"
if [[ ! -f "$last" ]]; then
  last="$DERIVED_DATA/SpeedCut-Info.plist"
fi
if [[ ! -f "$last" ]]; then last="$plist"; fi
number="$(plutil -extract CFBundleVersion raw "$last")"
version="$(plutil -extract CFBundleShortVersionString raw "$last")"
IFS=. read -r major minor patch <<< "$version"
rm -rf "$DERIVED_DATA"
mkdir -p "$DERIVED_DATA"
build_plist="$DERIVED_DATA/SpeedCut-Info.plist"
cp "$plist" "$build_plist"
plutil -replace CFBundleShortVersionString -string "$major.$minor.$((patch + 1))" "$build_plist"
plutil -replace CFBundleVersion -string "$((number + 1))" "$build_plist"

echo "🔨 正在编译 $SCHEME ($CONFIGURATION)..."
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "$destination" \
  -derivedDataPath "$DERIVED_DATA" \
  INFOPLIST_FILE="$build_plist" \
  -allowProvisioningUpdates \
  build

cp "$build_plist" "$version_file"
if [[ "$BUILD_ONLY" -eq 1 ]]; then
  exit 0
fi

BUILD_SETTINGS="$(xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "id=$DEVICE_UDID" \
  -derivedDataPath "$DERIVED_DATA" \
  -showBuildSettings 2>/dev/null)"

BUILT_PRODUCTS_DIR="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/^[[:space:]]*BUILT_PRODUCTS_DIR = / {print $2; exit}')"
FULL_PRODUCT_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/^[[:space:]]*FULL_PRODUCT_NAME = / {print $2; exit}')"
RESOLVED_BUNDLE_ID="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = / {print $2; exit}')"

if [[ -n "$RESOLVED_BUNDLE_ID" ]]; then
  BUNDLE_ID="$RESOLVED_BUNDLE_ID"
fi

APP_PATH="$BUILT_PRODUCTS_DIR/$FULL_PRODUCT_NAME"
if [[ ! -d "$APP_PATH" ]]; then
  echo "❌ 未找到编译产物: $APP_PATH" >&2
  exit 1
fi

echo "📦 正在安装到 $DEVICE_NAME..."
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"

if [[ "$AUTO_LAUNCH" -eq 1 ]]; then
  echo "🚀 正在启动 $BUNDLE_ID..."
  xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID"
fi

echo "✅ 完成！$SCHEME ($CONFIGURATION) 已安装到 ${DEVICE_NAME}。"
