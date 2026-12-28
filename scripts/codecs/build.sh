#!/usr/bin/env bash
# Build only the local-file demuxers and decoders needed by the editor.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
sdk="${1:-${PLATFORM_NAME:-macosx}}"
arch="${2:-arm64}"
case "$sdk" in
  macosx) target="$arch-apple-macos14.0" ;;
  iphoneos) target="$arch-apple-ios17.0" ;;
  iphonesimulator) target="$arch-apple-ios17.0-simulator" ;;
  *) exit 2 ;;
esac
base="$root/Build/Codecs"
prefix="$base/$sdk-$arch"
mkdir -p "$base/downloads"
cd "$base"
stamp="$(shasum -a 256 "$root/scripts/codecs/build.sh" | cut -d' ' -f1)"
if [[ -f "$prefix/.version" && "$(cat "$prefix/.version")" == "$stamp" ]]; then
  exit 0
fi

fetch() {
  local name="$1" url="$2" digest="$3" archive="downloads/$1.tar.xz"
  if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 3 "$url" -o "$archive.part"
    mv "$archive.part" "$archive"
  fi
  echo "$digest  $archive" | shasum -a 256 -c -
  if [[ ! -d "$name" ]]; then
    tar -xJf "$archive"
  fi
}
fetch dav1d-1.5.5 https://download.videolan.org/pub/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e
fetch ffmpeg-8.1.4 https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz 8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ ! -x "$base/tools/bin/meson" || ! -x "$base/tools/bin/ninja" ]]; then
  python3 -m venv "$base/tools"
  "$base/tools/bin/python" -m pip install --no-cache-dir meson==1.9.1 ninja==1.13.2
fi
export PATH="$base/tools/bin:$PATH"
sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
cc="$(xcrun --sdk "$sdk" -f clang)"
cpu=arm64
if [[ "$arch" == arm64 ]]; then cpu=aarch64; else cpu=x86_64; fi
rm -rf "$prefix"
mkdir -p "$prefix/ffbuild"
cat > "$prefix/cross.ini" <<EOF
[binaries]
c = ['$cc', '-target', '$target', '-isysroot', '$sysroot']
ar = 'ar'
strip = 'strip'
[host_machine]
system = 'darwin'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
EOF
"$base/tools/bin/meson" setup "$prefix/davbuild" dav1d-1.5.5 \
  --cross-file "$prefix/cross.ini" --prefix "$prefix" --libdir lib \
  --default-library static --buildtype release -Denable_tests=false -Denable_tools=false
ninja -j 6 -C "$prefix/davbuild" install
cd "$prefix/ffbuild"
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export PKG_CONFIG_PATH=""
"$base/ffmpeg-8.1.4/configure" --prefix="$prefix" --cc="$cc" --target-os=darwin \
  --enable-cross-compile --arch="$cpu" --sysroot="$sysroot" --extra-cflags="-target $target" \
  --extra-ldflags="-target $target" --disable-autodetect --disable-everything --disable-network \
  --disable-programs --disable-doc --disable-debug --disable-avdevice --disable-avfilter \
  --disable-x86asm --enable-small --enable-libdav1d --enable-zlib --enable-protocol=file \
  --enable-demuxer=matroska,mov,avi,mpegts,mpegps,flv,asf,ivf,ogg \
  --enable-parser=av1,h264,hevc,vp8,vp9,mpegvideo,mpeg4video,aac,ac3,mpegaudio,opus,vorbis,flac,dca \
  --enable-decoder=libdav1d,h264,hevc,vp8,vp9,mpeg4,mpeg1video,mpeg2video,mjpeg,wmv1,wmv2,wmv3,vc1,flv,h263,theora,prores,ffv1 \
  --enable-decoder=aac,aac_latm,mp3,mp3float,mp2,opus,vorbis,flac,ac3,eac3,dca,alac,wmav1,wmav2,pcm_s16le,pcm_s24le,pcm_f32le,pcm_s16be
make -j 6 install
cd "$base"
rm -rf "$prefix/ffbuild" "$prefix/davbuild"
echo "$stamp" > "$prefix/.version"
