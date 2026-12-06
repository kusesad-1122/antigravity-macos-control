#!/bin/bash
set -euo pipefail

PLUGIN_NAME="antigravity-macos-control"
PLUGINS_DIR="${ANTIGRAVITY_PLUGINS_DIR:-$HOME/.gemini/config/plugins}"
MEMORY_DIR="${ANTIGRAVITY_MACOS_HOME:-$HOME/Library/Application Support/antigravity-macos-control}"
PURGE_MEMORY=0

for arg in "$@"; do
  case "$arg" in
    --purge-memory) PURGE_MEMORY=1 ;;
    -h|--help)
      echo "Usage: ./scripts/uninstall.sh [--purge-memory]"
      echo "  Unlinks $PLUGINS_DIR/$PLUGIN_NAME without modifying Antigravity's config.json."
      echo "  Pass --purge-memory to also delete $MEMORY_DIR."
      exit 0
      ;;
    *)
      echo "[uninstall] unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

TARGET="$PLUGINS_DIR/$PLUGIN_NAME"
if [[ -L "$TARGET" ]]; then
  rm -f "$TARGET"
  echo "[uninstall] Removed symlink $TARGET"
elif [[ -d "$TARGET" ]]; then
  rm -rf "$TARGET"
  echo "[uninstall] Removed plugin directory $TARGET"
else
  echo "[uninstall] No installed plugin found at $TARGET"
fi

if [[ "$PURGE_MEMORY" -eq 1 && -n "$MEMORY_DIR" && "$MEMORY_DIR" != "/" && "$MEMORY_DIR" != "$HOME" && -d "$MEMORY_DIR" ]]; then
  rm -rf "$MEMORY_DIR"
  echo "[uninstall] Purged persistent memory directory $MEMORY_DIR"
fi

echo "[uninstall] Done! Restart Antigravity to complete removal."
