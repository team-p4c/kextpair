#!/bin/zsh
# Builds a universal (Apple silicon + Intel) "KEXTPair.app" into dist/.
# The bundle is ad-hoc signed. Set CODESIGN_IDENTITY to sign with your own
# Developer ID instead.
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
source "$SCRIPT_DIR/version.sh"

APP_NAME="KEXTPair"
APP_DIR="$PROJECT_DIR/dist/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SOURCE_RESOURCES="$PROJECT_DIR/Sources/KEXTPair/Resources"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

binaries=()
for arch in arm64 x86_64; do
    scratch="$PROJECT_DIR/.build-$arch"
    triple="$arch-apple-macosx12.0"
    xcrun swift build \
        --package-path "$PROJECT_DIR" \
        --scratch-path "$scratch" \
        --triple "$triple" \
        -c release \
        --product KEXTPair
    bin_dir="$(xcrun swift build \
        --package-path "$PROJECT_DIR" \
        --scratch-path "$scratch" \
        --triple "$triple" \
        -c release --show-bin-path)"
    binaries+=("$bin_dir/KEXTPair")
done

rm -rf -- "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$RESOURCES_DIR"
lipo -create "${binaries[@]}" -output "$CONTENTS_DIR/MacOS/KEXTPair"
# Drop debug and local symbols; they carry absolute paths from the build machine.
strip -S -x "$CONTENTS_DIR/MacOS/KEXTPair"

cp "$SOURCE_RESOURCES/AppIcon.icns" "$RESOURCES_DIR/"
xcrun xcstringstool compile "$PROJECT_DIR/Localization/Localizable.xcstrings" \
    --output-directory "$RESOURCES_DIR"

PLIST="$CONTENTS_DIR/Info.plist"
plutil -create xml1 "$PLIST"
plutil -insert CFBundleName -string "$APP_NAME" "$PLIST"
plutil -insert CFBundleDisplayName -string "$APP_NAME" "$PLIST"
plutil -insert CFBundleIdentifier -string "$BUNDLE_IDENTIFIER" "$PLIST"
plutil -insert CFBundleExecutable -string "KEXTPair" "$PLIST"
plutil -insert CFBundlePackageType -string "APPL" "$PLIST"
plutil -insert CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -insert CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"
plutil -insert CFBundleIconFile -string "AppIcon" "$PLIST"
plutil -insert CFBundleDevelopmentRegion -string "en" "$PLIST"
plutil -insert CFBundleLocalizations -json '["en","ko"]' "$PLIST"
plutil -insert LSApplicationCategoryType -string "public.app-category.developer-tools" "$PLIST"
plutil -insert LSMinimumSystemVersion -string "12.0" "$PLIST"
plutil -insert NSHighResolutionCapable -bool true "$PLIST"
plutil -insert NSHumanReadableCopyright -string "Released under the MIT License." "$PLIST"

codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" "$APP_DIR"
codesign --verify --strict "$APP_DIR"

print "$APP_DIR"
