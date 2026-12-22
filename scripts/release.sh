#!/usr/bin/env bash
# Build a Developer ID-signed Release and install it locally.
set -Eeuo pipefail

trap 'echo "error: release failed at line $LINENO (exit $?)." >&2' ERR

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_DIR="$REPO_ROOT/Dream Of Spring"
PROJECT="$PROJECT_DIR/Dream Of Spring.xcodeproj"
SCHEME="Dream Of Spring"
APP_NAME="Dream Of Spring.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
TEAM_ID="${TEAM_ID:-HZPG29W5S5}"

if [[ ! -d "$DEVELOPER_DIR" ]]; then
    echo "error: Xcode not found at $DEVELOPER_DIR" >&2
    exit 1
fi

echo "==> Checking for Developer ID Application certificate…"
IDENTITIES="$(security find-identity -p codesigning -v 2>/dev/null || true)"
if ! grep -q "Developer ID Application" <<< "$IDENTITIES"; then
    echo "error: no 'Developer ID Application' certificate found in keychain." >&2
    echo "       Create one in Xcode → Settings → Accounts → Manage Certificates" >&2
    echo "       (the '+' menu, pick 'Developer ID Application')." >&2
    exit 1
fi

# mktemp -t ignores TMPDIR on macOS.
TEMP_ROOT="${TMPDIR:-/tmp}"
DERIVED="$(mktemp -d "${TEMP_ROOT%/}/dos-build.XXXXXXXX")"
STAGE="$(mktemp -d "${TEMP_ROOT%/}/dos-stage.XXXXXXXX")"
cleanup() {
    local status=$?
    if [[ "$status" == 0 ]]; then
        rm -rf "$DERIVED" "$STAGE"
    else
        echo "Build and staging files kept for diagnosis:" >&2
        echo "  $DERIVED" >&2
        echo "  $STAGE" >&2
    fi
}
trap cleanup EXIT

ARCHIVE="$DERIVED/Dream Of Spring.xcarchive"
EXPORT_DIR="$STAGE/exported"
EXPORT_OPTS="$STAGE/ExportOptions.plist"
mkdir -p "$EXPORT_DIR"

echo "==> Archiving Release configuration…"
xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    -archivePath "$ARCHIVE" \
    -derivedDataPath "$DERIVED" \
    -quiet

cat > "$EXPORT_OPTS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
    <key>signingStyle</key>
    <string>automatic</string>
</dict>
</plist>
EOF

echo "==> Exporting with Developer ID Application signing…"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_OPTS" \
    -quiet

EXPORTED_APP="$EXPORT_DIR/$APP_NAME"
if [[ ! -d "$EXPORTED_APP" ]]; then
    echo "error: export did not produce $EXPORTED_APP" >&2
    exit 1
fi

# Check the leaf certificate before using it to sign the helper.
echo "==> Confirming signature…"
SIG_DUMP="$(codesign -dvv "$EXPORTED_APP" 2>&1)"
SIG_AUTHORITY="$(grep -m 1 '^Authority=' <<< "$SIG_DUMP" || true)"
echo "    $SIG_AUTHORITY"
if [[ "$SIG_AUTHORITY" != "Authority=Developer ID Application:"* ]]; then
    echo "error: exported app is not signed with Developer ID Application" >&2
    echo "       (got: $SIG_AUTHORITY)" >&2
    exit 1
fi

# Certificate names need not be unique (for example, after renewal). Use the
# SHA-1 fingerprint of the leaf certificate Xcode actually used for the export.
codesign -d --extract-certificates="$STAGE/signing-cert-" "$EXPORTED_APP"
SIGNING_IDENTITY="$(shasum -a 1 "$STAGE/signing-cert-0" | awk '{print $1}')"

# The daemon is built by a script rather than a nested Xcode target. Explicitly
# re-sign it with the exported Developer ID and a secure timestamp,
# then reseal the app while preserving its exported entitlements.
HELPER="$EXPORTED_APP/Contents/MacOS/DreamOfSpringLidHelper"
HELPER_ID="art.gardenplanner.Dream-Of-Spring.LidHelper"
# A standalone executable defaults to its filename when re-signed. Both
# launchd and the app's XPC connection require the service identifier.
codesign --force --options runtime --timestamp --identifier "$HELPER_ID" \
    --sign "$SIGNING_IDENTITY" "$HELPER"
codesign --force --timestamp --preserve-metadata=identifier,entitlements,requirements,flags,runtime \
    --sign "$SIGNING_IDENTITY" "$EXPORTED_APP"
codesign --verify --deep --strict "$EXPORTED_APP"
codesign --verify --strict --all-architectures \
    -R="anchor apple generic and identifier \"$HELPER_ID\" and certificate leaf[subject.OU] = \"$TEAM_ID\"" "$HELPER"

bash "$REPO_ROOT/scripts/install-bundle.sh" "$EXPORTED_APP" "$INSTALL_DIR"
echo "Installed $INSTALL_DIR/$APP_NAME"
echo "Launch with: open '$INSTALL_DIR/$APP_NAME'"
