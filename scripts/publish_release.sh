#!/usr/bin/env bash
# Build Universal btScreen release artifacts (.zip, .dmg, .pkg, SHA256SUMS.txt)
# and publish them to GitHub Releases via `gh` so the in-app updater can deliver upgrades.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/build/dist"

VERSION="${1:-${APP_VERSION:-1.4.0}}"
VERSION="${VERSION#v}"
VERSION="${VERSION#V}"
TAG="v${VERSION}"
BUILD_NUM="${BUILD_NUMBER:-9}"
REPO="${GITHUB_REPO:-redPeak5421/btScreen}"
NOTES_FILE="${RELEASE_NOTES_FILE:-}"

echo "==> Building & packaging btScreen ${TAG} (Build ${BUILD_NUM}) for ${REPO}..."
APP_VERSION="$VERSION" BUILD_NUMBER="$BUILD_NUM" GITHUB_REPO="$REPO" /bin/bash "$SCRIPT_DIR/package_release.sh"

ARTIFACT_BASENAME="btScreen-${VERSION}-macOS-Universal"
ZIP_FILE="$DIST_DIR/${ARTIFACT_BASENAME}.zip"
DMG_FILE="$DIST_DIR/${ARTIFACT_BASENAME}.dmg"
PKG_FILE="$DIST_DIR/${ARTIFACT_BASENAME}.pkg"
SUMS_FILE="$DIST_DIR/SHA256SUMS.txt"

for f in "$ZIP_FILE" "$DMG_FILE" "$PKG_FILE" "$SUMS_FILE"; do
    if [[ ! -f "$f" ]]; then
        echo "Error: Expected release artifact missing: $f" >&2
        exit 1
    fi
done

GH_NOTES_ARGS=(--generate-notes)
if [[ -n "$NOTES_FILE" ]] && [[ -f "$NOTES_FILE" ]]; then
    GH_NOTES_ARGS=(--notes-file "$NOTES_FILE")
fi

echo "==> Publishing GitHub Release ${TAG} to ${REPO}..."
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "    Release ${TAG} already exists; uploading/replacing assets..."
    gh release upload "$TAG" "$ZIP_FILE" "$DMG_FILE" "$PKG_FILE" "$SUMS_FILE" --clobber --repo "$REPO"
else
    gh release create "$TAG" \
        "$ZIP_FILE" \
        "$DMG_FILE" \
        "$PKG_FILE" \
        "$SUMS_FILE" \
        --repo "$REPO" \
        --title "btScreen ${TAG}" \
        "${GH_NOTES_ARGS[@]}"
fi

echo "==> Published GitHub Release: https://github.com/${REPO}/releases/tag/${TAG}"
