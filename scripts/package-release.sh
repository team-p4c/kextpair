#!/bin/zsh
# Builds the app and packs it into dist/KEXTPair-<version>.dmg and
# .zip, and the command-line tool into dist/kextpair-cli-<version>.zip, each
# with a SHA-256 file. The disk image opens to the app next to an Applications
# link, so people install by dragging one onto the other. Every archive is
# opened again to check that the signature and every file survived.
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
source "$SCRIPT_DIR/version.sh"

APP_NAME="KEXTPair"
APP_DIR="$PROJECT_DIR/dist/$APP_NAME.app"
ARCHIVE="$PROJECT_DIR/dist/KEXTPair-$VERSION.zip"
DISK_IMAGE="$PROJECT_DIR/dist/KEXTPair-$VERSION.dmg"
CLI_ARCHIVE="$PROJECT_DIR/dist/kextpair-cli-$VERSION.zip"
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

rm -f -- "$CLI_ARCHIVE" "$CLI_ARCHIVE.sha256"
ditto -c -k --sequesterRsrc "$PROJECT_DIR/dist/kextpair" "$CLI_ARCHIVE"
(cd "${CLI_ARCHIVE:h}" && shasum -a 256 "${CLI_ARCHIVE:t}" > "${CLI_ARCHIVE:t}.sha256")
mkdir -p "$VERIFY_ROOT/cli"
ditto -x -k "$CLI_ARCHIVE" "$VERIFY_ROOT/cli"
codesign --verify --strict "$VERIFY_ROOT/cli/kextpair"
cmp "$PROJECT_DIR/dist/kextpair" "$VERIFY_ROOT/cli/kextpair"
archs=" $(lipo -archs "$VERIFY_ROOT/cli/kextpair") "
[[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]]
(cd "${CLI_ARCHIVE:h}" && shasum -a 256 -c "${CLI_ARCHIVE:t}.sha256")

print "$DISK_IMAGE"
print "$ARCHIVE"
print "$CLI_ARCHIVE"
