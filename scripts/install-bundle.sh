#!/usr/bin/env bash
# Shared by the local build and the packaged Install.command.
set -euo pipefail

SOURCE="$1"
DEST="$2/Dream Of Spring.app"
if [[ ! -d "$SOURCE" || -L "$SOURCE" || -L "$DEST" || ( -e "$DEST" && ! -d "$DEST" ) ]]; then
    echo "error: expected app bundles at $SOURCE and $DEST" >&2
    exit 1
fi

# Copy before quitting. Stage on the destination volume so both moves are
# renames, even when the downloaded app is on another disk.
STAGE="$(mktemp -d "$2/.dream-of-spring.XXXXXXXX")"
cleanup() {
    local status=$?
    if [[ -d "$STAGE/previous" && -d "$STAGE/new" ]]; then
        if [[ -e "$DEST" || -L "$DEST" ]] || ! mv "$STAGE/previous" "$DEST"; then
            echo "error: recover your previous app from $STAGE/previous" >&2
            exit 1
        fi
    fi
    rm -rf "$STAGE"
    exit "$status"
}
trap cleanup EXIT

echo "==> Staging $SOURCE"
ditto "$SOURCE" "$STAGE/new"
for binary in "Dream Of Spring" DreamOfSpringLidHelper; do
    if [[ ! -x "$STAGE/new/Contents/MacOS/$binary" ]]; then
        echo "error: missing executable $binary in the staged app" >&2
        exit 1
    fi
done
echo "==> Quitting any running instance…"
bash "$(dirname "$0")/quit-app.sh"
if [[ -d "$DEST" ]]; then
    mv "$DEST" "$STAGE/previous"
fi
echo "==> Installing to $DEST"
mv "$STAGE/new" "$DEST"
