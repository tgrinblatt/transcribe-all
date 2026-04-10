#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

echo "==> Building release binary…"
swift build -c release

APP="TranscribeAll.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

cp .build/release/TranscribeAll "$APP/Contents/MacOS/TranscribeAll"
cp Sources/TranscribeAll/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Prefer a real Apple Development certificate if one is available — that's
# what keeps macOS TCC happy across rebuilds. Fall back to self-signed, then
# ad-hoc as last resort. Ad-hoc produces a fresh CDHash every build and trips
# the "denied" cache, which is why permissions kept getting lost.
IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null || true)

if echo "$IDENTITIES" | grep -q "Apple Development:"; then
    SIGN_IDENTITY=$(echo "$IDENTITIES" | grep "Apple Development:" | head -1 | sed 's/.*"\(.*\)"/\1/')
    echo "==> Signing with '$SIGN_IDENTITY'"
    codesign --force --deep --sign "$SIGN_IDENTITY" --identifier com.tyler.transcribeall "$APP"
elif echo "$IDENTITIES" | grep -q "TranscribeAll Developer"; then
    echo "==> Signing with 'TranscribeAll Developer' (self-signed)"
    codesign --force --deep --sign "TranscribeAll Developer" --identifier com.tyler.transcribeall "$APP"
else
    echo "==> No stable codesigning identity found — falling back to ad-hoc."
    echo "    Run ./setup-signing.sh or sign into Xcode with your Apple ID to stop TCC from forgetting permissions."
    codesign --force --deep --sign - --identifier com.tyler.transcribeall "$APP"
fi

# Kill any stale instance — a running process still holds the previous CDHash.
pkill -x TranscribeAll >/dev/null 2>&1 || true

# Sync the diarization bridge script to its expected location so the app
# always runs the version checked into the project, not a stale copy.
SUPPORT_DIR="$HOME/Library/Application Support/TranscribeAll"
mkdir -p "$SUPPORT_DIR"
cp diarize.py "$SUPPORT_DIR/diarize.py"

echo "==> Built $APP"
echo "Open it with: open $APP"
echo
echo "If permissions get confused after a rebuild, run: ./reset-permissions.sh"
