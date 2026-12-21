#!/bin/sh
# Builds (once, cached under build/whisper-src/) and bundles a 100% static,
# self-contained MIT-licensed whisper-cli binary into:
#   <App.app>/Contents/Resources/whisper/bin/whisper-cli
#
# Uses Apple's built-in Accelerate framework (zero Homebrew dylibs or .so
# plugins) so Nits.app can be distributed standalone to any Mac.
set -eu

APP_PATH="${1:?usage: bundle-whisper.sh <path/to/Nits.app>}"
ARCH="${2:-$(uname -m)}"
MIN_MACOS="${3:-14.0}"

WHISPER_TAG="v1.8.3"
CACHE_DIR="build/whisper-cache"
SRC_DIR="$CACHE_DIR/whisper.cpp-$WHISPER_TAG"
BUILD_DIR="$CACHE_DIR/build-$ARCH"
CACHED_BIN="$CACHE_DIR/whisper-cli-$ARCH"

DEST="$APP_PATH/Contents/Resources/whisper"
BIN_DIR="$DEST/bin"

if [ ! -x "$CACHED_BIN" ]; then
  if ! command -v cmake >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
    echo "note: cmake/git not found — skipping embedded whisper-cli build"
    exit 0
  fi

  mkdir -p "$CACHE_DIR"
  if [ ! -d "$SRC_DIR/.git" ]; then
    echo "Fetching whisper.cpp ($WHISPER_TAG)..."
    git clone --depth 1 --branch "$WHISPER_TAG" https://github.com/ggml-org/whisper.cpp.git "$SRC_DIR"
  fi

  echo "Building static whisper-cli ($ARCH, Accelerate, zero external dylibs)..."
  cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_BACKEND_DL=OFF \
    -DGGML_METAL=OFF \
    -DGGML_OPENMP=OFF \
    -DGGML_ACCELERATE=ON \
    -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF >/dev/null

  NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  cmake --build "$BUILD_DIR" --target whisper-cli -j "$NCPU" >/dev/null

  cp "$BUILD_DIR/bin/whisper-cli" "$CACHED_BIN"
  chmod +x "$CACHED_BIN"
fi

rm -rf "$DEST"
mkdir -p "$BIN_DIR"
cp "$CACHED_BIN" "$BIN_DIR/whisper-cli"
if [ -f "$SRC_DIR/LICENSE" ]; then
  cp "$SRC_DIR/LICENSE" "$DEST/LICENSE-whisper.cpp"
fi
codesign --force --sign - "$BIN_DIR/whisper-cli" >/dev/null 2>&1
echo "Bundled self-contained static whisper-cli into $BIN_DIR/whisper-cli"
