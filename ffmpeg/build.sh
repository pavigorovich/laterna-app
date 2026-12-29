#!/bin/bash
# Builds an LGPL-only FFmpeg as FFmpeg.xcframework of a dynamic FFmpeg.framework (arm64: macOS, iOS, tvOS +
# simulators), its headers for the CFFmpeg target, the source package the LGPL asks to publish (source/),
# and macOS ffmpeg/ffprobe CLIs that the test suite uses to generate fixtures.
# The work dir is outside the repo on purpose: FFmpeg's configure dislikes non-ASCII paths.
set -euo pipefail

VERSION="${FFMPEG_VERSION:-9.1}"
MIN_OS="${MIN_OS:-26.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${FFMPEG_WORK_DIR:-$HOME/Library/Caches/RavlykBuild/ffmpeg-$VERSION}"
SRC="$WORK/src"
JOBS="$(sysctl -n hw.ncpu)"
# Host-side tools (and the macOS CLI build) need a default SDK when clang is not run through xcrun.
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"

log() { echo "[$(date +%H:%M:%S)] $*"; }

mkdir -p "$WORK"
if [ ! -f "$SRC/configure" ]; then
  log "download ffmpeg-$VERSION"
  curl -fsSL --retry 3 "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz" -o "$WORK/ffmpeg.tar.xz"
  rm -rf "$SRC" && mkdir -p "$SRC"
  tar -xJf "$WORK/ffmpeg.tar.xz" -C "$SRC" --strip-components 1
fi

LIB_FLAGS=(
  --disable-autodetect --enable-zlib --enable-iconv
  --enable-static --disable-shared --enable-pic
  --disable-programs --disable-doc --disable-debug
  --disable-avdevice --disable-avfilter --disable-swscale
  --disable-network --disable-hwaccels
  --disable-encoders --enable-encoder=alac,flac,aac,ac3,eac3
  --disable-muxers
  --disable-protocols --enable-protocol=file
)

run_configure() { # build_dir log_prefix configure_args...
  local dir=$1; shift
  if ! (cd "$dir" && "$SRC/configure" "$@" > configure.log 2>&1); then
    tail -20 "$dir/configure.log"; tail -30 "$dir/ffbuild/config.log" 2>/dev/null; exit 1
  fi
  if ! (cd "$dir" && make -j"$JOBS" > make.log 2>&1 && make install > install.log 2>&1); then
    grep -m20 -E ' error|Error ' "$dir/make.log"; exit 1
  fi
}

build_slice() { # name sdk triple
  local name=$1 sdk=$2 triple=$3
  local dir="$WORK/build/$name" prefix="$WORK/install/$name"
  # A change to LIB_FLAGS invalidates the cached slice.
  if [ -f "$prefix/lib/libavformat.a" ] && [ "$(cat "$prefix/.flags" 2>/dev/null)" = "${LIB_FLAGS[*]}" ]; then
    log "$name: cached"; return 0
  fi
  local sysroot cc
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cc="$(xcrun --sdk "$sdk" -f clang)"
  rm -rf "$dir" && mkdir -p "$dir"
  log "$name: building"
  run_configure "$dir" --prefix="$prefix" \
    --enable-cross-compile --target-os=darwin --arch=aarch64 \
    --cc="$cc" --sysroot="$sysroot" \
    --extra-cflags="-target $triple -isysroot $sysroot" \
    --extra-ldflags="-target $triple -isysroot $sysroot" \
    "${LIB_FLAGS[@]}"
  echo "${LIB_FLAGS[*]}" > "$prefix/.flags"
  log "$name: done"
}

# The LGPL lets an app use FFmpeg only in a way that lets its user swap in their own build of it, so the app
# embeds this dynamic framework, linked from the slice's static libraries, instead of linking FFmpeg into itself.
make_framework() { # name sdk triple platform
  local name=$1 sdk=$2 triple=$3 platform=$4
  local prefix="$WORK/install/$name" root="$WORK/frameworks/$name/FFmpeg.framework"
  local binary=FFmpeg resources=. minimum=MinimumOSVersion
  if [ "$platform" = MacOSX ]; then
    binary=Versions/A/FFmpeg resources=Versions/A/Resources minimum=LSMinimumSystemVersion
  fi
  rm -rf "$root" && mkdir -p "$root/$resources" "$(dirname "$root/$binary")"
  local sysroot; sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  "$(xcrun --sdk "$sdk" -f clang)" -dynamiclib -target "$triple" -isysroot "$sysroot" -o "$root/$binary" \
    -install_name "@rpath/FFmpeg.framework/$binary" -compatibility_version 1 -current_version "$VERSION" \
    -Wl,-all_load "$prefix/lib/libavformat.a" "$prefix/lib/libavcodec.a" \
    "$prefix/lib/libswresample.a" "$prefix/lib/libavutil.a" -lz -liconv \
    -Wl,-exported_symbols_list,"$HERE/exports.txt" -Wl,-dead_strip
  if [ "$platform" = MacOSX ]; then
    ln -s A "$root/Versions/Current"
    ln -s Versions/Current/FFmpeg "$root/FFmpeg"
    ln -s Versions/Current/Resources "$root/Resources"
  fi
  cat > "$root/$resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>FFmpeg</string>
	<key>CFBundleIdentifier</key><string>org.ffmpeg.FFmpeg</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>FFmpeg</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
	<key>$minimum</key><string>$MIN_OS</string>
</dict>
</plist>
EOF
  cp "$HERE/PrivacyInfo.xcprivacy" "$root/$resources/"
  log "$name: FFmpeg.framework"
}

build_tools() {
  local dir="$WORK/build/tools" prefix="$WORK/install/tools"
  if [ ! -x "$prefix/bin/ffmpeg" ]; then
    rm -rf "$dir" && mkdir -p "$dir"
    log "tools: building"
    local sysroot; sysroot="$(xcrun --sdk macosx --show-sdk-path)"
    run_configure "$dir" --prefix="$prefix" --cc="$(xcrun -f clang)" \
      --extra-cflags="-target arm64-apple-macos$MIN_OS -isysroot $sysroot" \
      --extra-ldflags="-target arm64-apple-macos$MIN_OS -isysroot $sysroot" \
      --disable-autodetect --enable-zlib --enable-iconv \
      --enable-videotoolbox --enable-audiotoolbox \
      --extra-libs=-liconv --disable-doc --disable-debug --disable-network --disable-ffplay
  fi
  mkdir -p "$HERE/tools"
  cp "$prefix/bin/ffmpeg" "$prefix/bin/ffprobe" "$HERE/tools/"
  log "tools: done"
}

SLICES=(
  "macos    macosx           arm64-apple-macos$MIN_OS          MacOSX"
  "ios      iphoneos         arm64-apple-ios$MIN_OS            iPhoneOS"
  "ios-sim  iphonesimulator  arm64-apple-ios$MIN_OS-simulator  iPhoneSimulator"
  "tvos     appletvos        arm64-apple-tvos$MIN_OS           AppleTVOS"
  "tvos-sim appletvsimulator arm64-apple-tvos$MIN_OS-simulator AppleTVSimulator"
)
args=()
for slice in "${SLICES[@]}"; do
  read -r name sdk triple platform <<< "$slice"
  build_slice "$name" "$sdk" "$triple"
  make_framework "$name" "$sdk" "$triple" "$platform"
  args+=(-framework "$WORK/frameworks/$name/FFmpeg.framework")
done

rm -rf "$HERE/FFmpeg.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$HERE/FFmpeg.xcframework" > /dev/null
log "xcframework: done"

# FFmpeg's own headers next to the CFFmpeg module map and shim.h, which live in the repository.
HEADERS="$HERE/CFFmpeg/include"
rm -rf "$HEADERS"/lib*
cp -R "$WORK/install/macos/include/"lib* "$HEADERS/"

# What the LGPL asks to publish with the app: the FFmpeg source, unmodified, and how it was built.
SOURCE="$HERE/source"
rm -rf "$SOURCE" && mkdir -p "$SOURCE"
[ -f "$WORK/ffmpeg.tar.xz" ] || curl -fsSL --retry 3 "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz" -o "$WORK/ffmpeg.tar.xz"
cp "$WORK/ffmpeg.tar.xz" "$SOURCE/ffmpeg-$VERSION.tar.xz"
cp "$HERE/build.sh" "$HERE/exports.txt" "$SOURCE/"
cat > "$SOURCE/README.txt" <<EOF
Laterna uses libraries from the FFmpeg project (https://ffmpeg.org) under the LGPLv2.1.
ffmpeg-$VERSION.tar.xz is the unmodified FFmpeg $VERSION release, the exact source of FFmpeg.framework.
build.sh configures it with LIB_FLAGS (LGPL only: no --enable-gpl, no --enable-nonfree) and links
libavformat, libavcodec, libswresample and libavutil into the dynamic FFmpeg.framework the app embeds,
exporting the symbols in exports.txt. Build your own with build.sh and put it in place of
Laterna.app/Frameworks/FFmpeg.framework (Contents/Frameworks on a Mac), then sign the app again.
EOF
log "source: $SOURCE"

build_tools
log "all done"
