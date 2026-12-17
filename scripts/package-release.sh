#!/bin/zsh
# Builds the app and packs it into dist/KEXTPair-<version>.dmg and
# .zip, each with a SHA-256 file. The disk image opens to the app next to an
# Applications link, so people install by dragging one onto the other. Both
# archives are opened again to check that the signature and every file survived.
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
source "$SCRIPT_DIR/version.sh"

APP_NAME="KEXTPair"
APP_DIR="$PROJECT_DIR/dist/$APP_NAME.app"
ARCHIVE="$PROJECT_DIR/dist/KEXTPair-$VERSION.zip"
DISK_IMAGE="$PROJECT_DIR/dist/KEXTPair-$VERSION.dmg"
VERIFY_ROOT="$(mktemp -d "${TMPDIR:-/private/tmp}/KEXTPair-verify.XXXXXX")"
MOUNT_POINT="$VERIFY_ROOT/mount"
cleanup() {
    [[ -d "$MOUNT_POINT" ]] && hdiutil detach -quiet "$MOUNT_POINT" 2>/dev/null || true
    rm -rf -- "$VERIFY_ROOT"
}
trap cleanup EXIT

"$SCRIPT_DIR/build-app.sh"

rm -f -- "$ARCHIVE" "$ARCHIVE.sha256"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ARCHIVE"
(cd "${ARCHIVE:h}" && shasum -a 256 "${ARCHIVE:t}" > "${ARCHIVE:t}.sha256")

ditto -x -k "$ARCHIVE" "$VERIFY_ROOT"
codesign --verify --deep --strict "$VERIFY_ROOT/$APP_NAME.app"
diff -r "$APP_DIR" "$VERIFY_ROOT/$APP_NAME.app"
(cd "${ARCHIVE:h}" && shasum -a 256 -c "${ARCHIVE:t}.sha256")

STAGE="$VERIFY_ROOT/stage"
mkdir -p "$STAGE"
ditto "$APP_DIR" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
rm -f -- "$DISK_IMAGE" "$DISK_IMAGE.sha256"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DISK_IMAGE"
(cd "${DISK_IMAGE:h}" && shasum -a 256 "${DISK_IMAGE:t}" > "${DISK_IMAGE:t}.sha256")

mkdir -p "$MOUNT_POINT"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MOUNT_POINT" "$DISK_IMAGE"
codesign --verify --deep --strict "$MOUNT_POINT/$APP_NAME.app"
diff -r "$APP_DIR" "$MOUNT_POINT/$APP_NAME.app"
[[ "$(readlink "$MOUNT_POINT/Applications")" == /Applications ]]
hdiutil detach -quiet "$MOUNT_POINT"
(cd "${DISK_IMAGE:h}" && shasum -a 256 -c "${DISK_IMAGE:t}.sha256")

print "$DISK_IMAGE"
print "$ARCHIVE"
