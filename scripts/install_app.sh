#!/usr/bin/env bash
# Install build/btScreen.app into /Applications (replacing any previous copy) and launch it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_APP="$ROOT_DIR/build/btScreen.app"
DEST_APP="/Applications/btScreen.app"

if [[ ! -d "$SRC_APP" ]]; then
    echo "Error: $SRC_APP not found. Run scripts/build_app.sh first." >&2
    exit 1
fi

echo "==> Verifying signature of $SRC_APP"
codesign --verify --deep --strict "$SRC_APP"

echo "==> Stopping running btScreen & device stubs (if any)"
pkill -x btScreen 2>/dev/null || true
pkill -x BTScreenDeviceStub 2>/dev/null || true
sleep 0.5

echo "==> Installing to $DEST_APP"
rm -rf "$DEST_APP"
ditto "$SRC_APP" "$DEST_APP"
codesign --verify --deep --strict "$DEST_APP"

echo "==> Launching $DEST_APP"
open "$DEST_APP"
echo "Installed: $DEST_APP"
