#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$ROOT/bin"
mkdir -p "$BIN_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[build] ERROR: antigravity-macos-control requires macOS (Darwin)." >&2
  exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
  echo "[build] ERROR: swiftc not found. Install Xcode Command Line Tools: xcode-select --install" >&2
  exit 1
fi

TMP_BIN="$BIN_DIR/antigravity-macos-driver.tmp.$$"
trap 'rm -f "$TMP_BIN"' EXIT

echo "[build] compiling antigravity-macos-driver from native/*.swift ..."
swiftc -swift-version 5 -O -whole-module-optimization \
  -framework Cocoa \
  -framework Carbon \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -framework ScreenCaptureKit \
  -o "$TMP_BIN" \
  "$ROOT/native/"*.swift

codesign --force --sign - --identifier com.antigravity.macos-control.driver "$TMP_BIN" >/dev/null 2>&1 || true
chmod +x "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_DIR/antigravity-macos-driver"

VERSION="$("$BIN_DIR/antigravity-macos-driver" --version)"
echo "[build] ok -> $BIN_DIR/antigravity-macos-driver ($VERSION)"
