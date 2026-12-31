#!/bin/bash
# Inspect the signed app without launching it against the user's profile.
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/aer.app
case "${1:-}" in
    '') bundle=dev.aer.browser ;;
    --preview) bundle=dev.aer.build-preview ;;
    *) echo "Usage: $0 [--preview]" >&2; exit 2 ;;
esac
codesign --verify --strict "$app"
if [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != "$bundle" ]]; then
    echo "FAIL: expected $bundle" >&2
    exit 1
fi
# Swift type metadata and reviewed package IDs survive strip -x.
markers="$(mktemp)"
trap 'rm -f "$markers"' EXIT
strings "$app/Contents/MacOS/aer" > "$markers"
require_marker() {
    if ! grep -Fxq -- "$1" "$markers"; then
        echo "FAIL: missing $1 in $bundle" >&2
        exit 1
    fi
}
if [[ -e "$app/Contents/Resources/setup-guide.mp4" ]] || grep -Fxq SetupGuideView "$markers"; then
    echo "FAIL: retired post-welcome guide in $bundle" >&2
    exit 1
fi
for feature in TabOverviewSurface SavedTabSetsSheet MusicIsland IslandPocket; do
    require_marker "$feature"
done
require_marker llimhhconnjiflfimocjggfjdlmlhblm # Reader
require_marker kkkbiiikppgjdiebcabomlbidfodipjg # Subtitles
require_marker eimadpbcbfnmbkopoojfekhnkhdbieeh # Styles
require_marker khncfooichmfjbepaaaebmommgaepoid # YouTube
if [[ "$bundle" == dev.aer.build-preview ]]; then
    require_marker 'aer Build Preview'
    require_marker InMemoryPasswordStore
    require_marker previewSoftensToolbarEdge
else
    require_marker KeychainPasswordStore
    require_marker softensToolbarEdge
    if grep -Fxq 'aer Build Preview' "$markers"; then
        echo 'FAIL: preview profile in regular build' >&2
        exit 1
    fi
fi
echo "PASS: $bundle signature, bundle ID, feature and profile markers"
