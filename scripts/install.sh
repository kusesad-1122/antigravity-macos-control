#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PLUGIN_NAME="antigravity-macos-control"
PLUGINS_DIR="${ANTIGRAVITY_PLUGINS_DIR:-$HOME/.gemini/config/plugins}"
NO_LINK=0

for arg in "$@"; do
  case "$arg" in
    --no-link) NO_LINK=1 ;;
    -h|--help)
      echo "Usage: ./scripts/install.sh [--no-link]"
      echo "  Builds the native Swift driver, runs self-tests, symlinks the plugin into"
      echo "  $PLUGINS_DIR/$PLUGIN_NAME (auto-discovered by Antigravity), and runs doctor."
      exit 0
      ;;
    *)
      echo "[install] unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[install] ERROR: $PLUGIN_NAME only supports macOS (Darwin)." >&2
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  echo "[install] ERROR: Node.js (>= 20) is required." >&2
  exit 1
fi

NODE_MAJOR="$(node -p 'Number(process.versions.node.split(".")[0])')"
if [[ "$NODE_MAJOR" -lt 20 ]]; then
  echo "[install] ERROR: Node.js >= 20 is required (found $(node -v))." >&2
  exit 1
fi

echo "[install] 1/4 Building self-contained native Swift driver..."
/bin/bash "$ROOT/scripts/build.sh"

echo "[install] 2/4 Running native self-tests..."
"$ROOT/bin/antigravity-macos-driver" --self-test

if [[ "$NO_LINK" -eq 0 ]]; then
  echo "[install] 3/4 Linking plugin into $PLUGINS_DIR/$PLUGIN_NAME ..."
  mkdir -p "$PLUGINS_DIR"
  TARGET="$PLUGINS_DIR/$PLUGIN_NAME"
  if [[ -L "$TARGET" ]]; then
    rm -f "$TARGET"
  elif [[ -e "$TARGET" ]]; then
    if [[ "$(cd "$TARGET" && pwd -P)" == "$ROOT" ]]; then
      echo "[install] Plugin is already installed directly at $TARGET"
    else
      BACKUP="${TARGET}.backup.$(date +%s)"
      echo "[install] Moving existing directory $TARGET -> $BACKUP"
      mv "$TARGET" "$BACKUP"
    fi
  fi
  if [[ ! -e "$TARGET" ]]; then
    ln -s "$ROOT" "$TARGET"
    echo "[install] Linked $TARGET -> $ROOT"
  fi
else
  echo "[install] 3/4 Skipping plugin symlink (--no-link)"
fi

echo "[install] 4/4 Running health check..."
DOCTOR_SCRIPT="$ROOT/scripts/doctor.mjs"
if [[ "$NO_LINK" -eq 0 && -f "$PLUGINS_DIR/$PLUGIN_NAME/scripts/doctor.mjs" ]]; then
  DOCTOR_SCRIPT="$PLUGINS_DIR/$PLUGIN_NAME/scripts/doctor.mjs"
fi
if node "$DOCTOR_SCRIPT"; then
  echo ""
  echo "[install] Done! Restart Antigravity to load $PLUGIN_NAME."
else
  echo ""
  echo "[install] Installed, but macOS Accessibility permission still needs to be granted."
  echo "  -> Open System Settings -> Privacy & Security -> Accessibility"
  echo "  -> Enable Antigravity (and Terminal if running tests from CLI), then restart Antigravity."
fi
