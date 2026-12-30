#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
if grep -rnE 'PlatformImage[[:space:]]*\([[:space:]]*contentsOfFile:' SpeedCut/Views; then
  echo "FAIL: INV-14 封面必须在后台解码"
  exit 1
fi
if grep -rnE 'PreExportCache\.pruneExpired|func generateThumbnails\(' SpeedCut/ ||
   awk '/^enum PreExportCache /,/^}/' SpeedCut/Services/MediaCacheManager.swift | grep 'func pruneExpired'; then
  echo "FAIL: INV-14 废弃的缓存清理或缩略图通路重新出现"
  exit 1
fi
if grep -nE 'abs\(.*srcEnd[[:space:]]*-[[:space:]]*.*srcStart\)[[:space:]]*<[[:space:]]*0\.05' SpeedCut/Views/TimelineTrackView.swift; then
  echo "FAIL: INV-12 时间轴需要使用 ClipSegment.isContinuous"
  exit 1
fi
