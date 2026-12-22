#!/usr/bin/env bash
# Exercise replacement and rollback with isolated bundles and no real app quits.
set -euo pipefail
# Under macOS's bash 3.2, `set -e` ignores a failing [[ ]], so check each one.
fail() { echo "FAIL: $1" >&2; exit 1; }
WORK="$(mktemp -d -t dos-install)"
trap 'rm -rf "$WORK"' EXIT
APP="Dream Of Spring.app"
mkdir -p "$WORK/bin" "$WORK/package/scripts" "$WORK/package/$APP/Contents/MacOS" "$WORK/Applications/$APP"
cp "$(dirname "$0")/../install-bundle.sh" "$WORK/package/scripts/"
cd "$WORK"
echo old > "Applications/$APP/version"
echo new > "package/$APP/version"
touch "package/$APP/Contents/MacOS/"{"Dream Of Spring",DreamOfSpringLidHelper}
chmod +x "package/$APP/Contents/MacOS/"*
echo 'echo quit >> "$WORK/events"' > package/scripts/quit-app.sh
cat > bin/ditto <<'MOCK'
#!/usr/bin/env bash
if [[ "$FAIL" == copy ]]; then exit 1; fi
exec /usr/bin/ditto "$@"
MOCK
cat > bin/mv <<'MOCK'
#!/usr/bin/env bash
if [[ "$FAIL" == move && "$1" == */new ]]; then exit 1; fi
exec /bin/mv "$@"
MOCK
chmod +x bin/*
export WORK PATH="$WORK/bin:$PATH"

for FAIL in copy incomplete move none; do
    export FAIL
    if [[ "$FAIL" == incomplete ]]; then chmod -x "package/$APP/Contents/MacOS/DreamOfSpringLidHelper"; fi
    status=0
    (cd package && bash scripts/install-bundle.sh "$APP" "$WORK/Applications") || status=$?
    if [[ "$FAIL" == none ]]; then
        [[ "$status" == 0 && "$(cat "Applications/$APP/version")" == new ]] || fail "the new app must be installed (exit $status)"
    else
        [[ "$status" != 0 && "$(cat "Applications/$APP/version")" == old ]] || fail "$FAIL failure must keep the old app (exit $status)"
    fi
    if [[ "$FAIL" == copy || "$FAIL" == incomplete ]]; then
        [[ ! -e events ]] || fail "$FAIL failure must not quit the running app"
        chmod +x "package/$APP/Contents/MacOS/DreamOfSpringLidHelper"
    fi
    [[ -z "$(find Applications -name '.dream-of-spring.*')" ]] || fail "$FAIL must not leave a staging folder"
done
[[ "$(grep -c quit events)" == 2 ]] || fail "only complete copies may quit the running app"
echo "PASS: failed copies preserve the running app, failed moves roll back, and replacements install cleanly"
