#!/bin/zsh
# Rebuilds Localization/Localizable.xcstrings from the strings the Swift
# compiler finds in the source, then applies Localization/ko.py.
#
#   scripts/localize.sh           update the catalog
#   scripts/localize.sh --check   fail if the catalog is out of date (CI)
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
CATALOG="$PROJECT_DIR/Localization/Localizable.xcstrings"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# The strings path is new on every run. That changes the compiler arguments,
# so every file is compiled again and every file reports its strings.
WORK="$(mktemp -d "${TMPDIR:-/private/tmp}/KEXTPair-localize.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

xcrun swift build \
    --package-path "$PROJECT_DIR" \
    --scratch-path "$PROJECT_DIR/.build-localize" \
    --product KEXTPair \
    -Xswiftc -emit-localized-strings \
    -Xswiftc -emit-localized-strings-path -Xswiftc "$WORK/strings" >/dev/null
ls "$WORK"/strings/*.stringsdata >/dev/null

cp "$CATALOG" "$WORK/Localizable.xcstrings"
xcrun xcstringstool sync "$WORK/Localizable.xcstrings" --stringsdata "$WORK"/strings/*.stringsdata
python3 -I -B "$PROJECT_DIR/Localization/apply.py" "$WORK/Localizable.xcstrings"

if [[ "${1:-}" == "--check" ]]; then
    if ! cmp -s "$CATALOG" "$WORK/Localizable.xcstrings"; then
        diff -u "$CATALOG" "$WORK/Localizable.xcstrings" || true
        print -u2 "Localizable.xcstrings is out of date. Run scripts/localize.sh and commit the result."
        exit 1
    fi
    print "Localizable.xcstrings is up to date."
else
    cp "$WORK/Localizable.xcstrings" "$CATALOG"
    print "Updated $CATALOG"
fi
