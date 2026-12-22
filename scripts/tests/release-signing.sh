#!/usr/bin/env bash
# Verify the exported certificate selection and the helper's XPC identity.
# Build and signing commands are mocked; no keychain or network access.
set -euo pipefail

# Under macOS's bash 3.2, `set -e` ignores a failing [[ ]], so check each one.
fail() { echo "FAIL: $1" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d -t dos-release-signing)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/scripts" "$WORK/Applications"
cp "$SCRIPT_DIR/../"{release,install-bundle}.sh "$WORK/scripts/"
echo 'echo quit >> "$SIGNING_LOG"' > "$WORK/scripts/quit-app.sh"

cat > "$WORK/bin/security" <<'MOCK'
#!/usr/bin/env bash
echo '1) FIRST "Developer ID Application: Test (TESTTEAM42)"'
echo '2) SECOND "Developer ID Application: Test (TESTTEAM42)"'
MOCK

cat > "$WORK/bin/xcodebuild" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == archive ]] && exit 0
while [[ $# -gt 0 ]]; do
    if [[ "$1" == -exportPath ]]; then
        binaries="$2/Dream Of Spring.app/Contents/MacOS"
        mkdir -p "$binaries"
        touch "$binaries/Dream Of Spring" "$binaries/DreamOfSpringLidHelper"
        chmod +x "$binaries/"*
        exit 0
    fi
    shift
done
exit 1
MOCK

cat > "$WORK/bin/codesign" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    -dvv)
        echo 'Authority=Developer ID Application: Test (TESTTEAM42)' >&2
        ;;
    -d)
        [[ "$2" == --extract-certificates=* ]] || { echo "FAIL: unexpected codesign arguments $*" >&2; exit 1; }
        printf 'exported certificate' > "${2#--extract-certificates=}0"
        ;;
    --force)
        if [[ "${@: -1}" == */DreamOfSpringLidHelper ]]; then
            [[ " $* " == *' --identifier art.gardenplanner.Dream-Of-Spring.LidHelper '* ]] || {
                echo 'FAIL: helper must retain its service identifier when re-signed' >&2
                exit 1
            }
        fi
        while [[ $# -gt 0 ]]; do
            if [[ "$1" == --sign ]]; then
                [[ "$2" == "$EXPECTED_IDENTITY" ]] || {
                    echo 'FAIL: signing must use the exported certificate fingerprint' >&2
                    exit 1
                }
                echo "signed:${@: -1}" >> "$SIGNING_LOG"
                exit 0
            fi
            shift
        done
        exit 1
        ;;
    --verify)
        if [[ "${@: -1}" == */DreamOfSpringLidHelper ]]; then
            [[ "$*" == *'identifier "art.gardenplanner.Dream-Of-Spring.LidHelper"'* &&
               "$*" == *'certificate leaf[subject.OU] = "TESTTEAM42"'* ]] || {
                echo 'FAIL: verification must require the helper identifier and team' >&2
                exit 1
            }
            if [[ "$FAIL_VERIFY" == yes ]]; then exit 73; fi
            echo verified-helper >> "$SIGNING_LOG"
        fi
        ;;
    *) exit 1 ;;
esac
MOCK

chmod +x "$WORK/bin/"*

export PATH="$WORK/bin:$PATH" DEVELOPER_DIR="$WORK" TMPDIR="$WORK/"
export TEAM_ID=TESTTEAM42 INSTALL_DIR="$WORK/Applications" SIGNING_LOG="$WORK/signing.log"
EXPECTED_IDENTITY="$(printf 'exported certificate' | shasum -a 1 | awk '{print $1}')"
export EXPECTED_IDENTITY
APP="$INSTALL_DIR/Dream Of Spring.app"

status=0
FAIL_VERIFY=yes "$WORK/scripts/release.sh" > "$WORK/output" 2>&1 || status=$?
if [[ "$status" != 73 || -e "$APP" ]] || grep -qx quit "$SIGNING_LOG"; then
    cat "$WORK/output" >&2
    echo 'FAIL: failed verification must stop before quitting or installing' >&2
    exit 1
fi
echo 'PASS: verification failure leaves the running app alone'

: > "$SIGNING_LOG"
FAIL_VERIFY=no "$WORK/scripts/release.sh"
[[ -x "$APP/Contents/MacOS/Dream Of Spring" && -x "$APP/Contents/MacOS/DreamOfSpringLidHelper" ]] ||
    fail 'the release must install both executables'
[[ "$(tail -2 "$SIGNING_LOG")" == $'verified-helper\nquit' ]] || fail 'the helper must be verified before quitting the app'
echo 'PASS: the verified release installs directly into the chosen directory'
[[ "$(grep -c '^signed:' "$WORK/signing.log")" == 2 ]] || fail 'exactly the helper and the app must be signed'
grep -q '/DreamOfSpringLidHelper$' "$WORK/signing.log"
grep -q '/Dream Of Spring.app$' "$WORK/signing.log"
echo 'PASS: helper and app use the exported certificate fingerprint despite duplicate names'
echo 'PASS: helper is signed and verified with the required service identifier and team'
