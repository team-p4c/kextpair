#!/bin/zsh
# Builds a universal (Apple silicon + Intel) "KEXTPair.app" into dist/, with
# the kextpair command-line tool inside it at Contents/Helpers/kextpair and
# beside it at dist/kextpair. Both are ad-hoc signed. Set CODESIGN_IDENTITY to
# sign with your own Developer ID instead.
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
tools=()
for arch in arm64 x86_64; do
    scratch="$PROJECT_DIR/.build-$arch"
    triple="$arch-apple-macosx12.0"
    for product in KEXTPair kextpair-cli; do
        xcrun swift build \
            --package-path "$PROJECT_DIR" \
            --scratch-path "$scratch" \
            --triple "$triple" \
            -c release \
            --product "$product"
    done
    bin_dir="$(xcrun swift build \
        --package-path "$PROJECT_DIR" \
        --scratch-path "$scratch" \
        --triple "$triple" \
        -c release --show-bin-path)"
    binaries+=("$bin_dir/KEXTPair")
    tools+=("$bin_dir/kextpair-cli")
done

rm -rf -- "$APP_DIR" "$PROJECT_DIR/dist/kextpair"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Helpers" "$RESOURCES_DIR"
lipo -create "${binaries[@]}" -output "$CONTENTS_DIR/MacOS/KEXTPair"
lipo -create "${tools[@]}" -output "$CONTENTS_DIR/Helpers/kextpair"
# Drop debug and local symbols; they carry absolute paths from the build machine.
strip -S -x "$CONTENTS_DIR/MacOS/KEXTPair" "$CONTENTS_DIR/Helpers/kextpair"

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

# Nested code is signed before the bundle that contains it.
codesign --force --options runtime --identifier "$BUNDLE_IDENTIFIER.cli" \
    --sign "${CODESIGN_IDENTITY:--}" "$CONTENTS_DIR/Helpers/kextpair"
codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

ditto "$CONTENTS_DIR/Helpers/kextpair" "$PROJECT_DIR/dist/kextpair"
codesign --verify --strict "$PROJECT_DIR/dist/kextpair"
[[ "$("$PROJECT_DIR/dist/kextpair" --version)" == "$VERSION" ]]

print "$APP_DIR"
print "$PROJECT_DIR/dist/kextpair"
