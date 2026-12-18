#!/bin/bash
# Offline checks by default. Supply an unchanged, signed Wide GitHub Notebooks
# CRX3 to also exercise real WebKit injection in an isolated disposable profile.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# > 2 )) || { (( $# == 2 )) && [[ "${1:-}" != "--reader-fixtures" && "${1:-}" != "--youtube-fixtures" && "${1:-}" != "--subtitle-fixtures" && "${1:-}" != "--store-fixtures" && "${1:-}" != "--review-matrix" && "${1:-}" != "--batch-fixtures" && "${1:-}" != "--filter-fixtures" && "${1:-}" != "--eyedropper-fixtures" && "${1:-}" != "--savvy-panel-fixtures" && "${1:-}" != "--panel-fixtures" && "${1:-}" != "--panel-account-fixtures" && "${1:-}" != "--selection-fixtures" && "${1:-}" != "--offscreen-fixtures" && "${1:-}" != "--offscreen-worker-fixtures" && "${1:-}" != "--image-compiler-fixtures" && "${1:-}" != "--basic-fixtures" && "${1:-}" != "--utility-fixtures" ]]; }; then
    printf 'Usage: %s [wide-github-notebooks.crx|compatibility-fixtures-dir|--store-fixtures DIR|--translate-smoke-ru|--review-matrix DIR|--batch-fixtures DIR|--filter-fixtures DIR|--eyedropper-fixtures DIR|--savvy-panel-fixtures DIR|--panel-fixtures DIR|--panel-account-fixtures DIR|--selection-fixtures DIR|--offscreen-fixtures DIR|--offscreen-worker-fixtures DIR|--image-compiler-fixtures DIR|--basic-fixtures DIR|--utility-fixtures DIR|--subtitle-fixtures DIR|--youtube-fixtures DIR|--reader-fixtures DIR]\n' "$0" >&2
    exit 2
fi
mkdir -p .build/tests .build/module-cache
d="$(mktemp -d "$PWD/.build/tests/web-extension.XXXXXX")"
compile() {
    xcrun swiftc -swift-version 5 -whole-module-optimization -parse-as-library \
        -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/WebExtensionPackage.swift "$@"
}
# Explicit opt-ins only. The fixture directory contains unmodified public
# CRX3 packages named <id>.crx (IDs in each test); never owner profiles.
runtime=(Sources/WebExtensionImageCompiler.swift Sources/ContentBlocker.swift Sources/WebExtensionDomainFilters.swift Sources/WebExtensionSidePanel.swift
         Sources/WebExtensionPanelAccount.swift Sources/AerLocalization.swift
         Sources/WebExtensionTransfer.swift Sources/WebExtensionPolicy.swift
         Sources/WebExtensionInteraction.swift Sources/WebExtensionLibrary.swift)
case "${1:-}" in
    --reader-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply signed Reader Mode and EasyReader fixtures" >&2; exit 2; }
        compile -D AER_READER_EXTENSION_TESTING "${runtime[@]}" Tests/StoreReaderModeTests.swift -o "$d/readers"
        "$d/readers" "$2"
        exit
        ;;
    --youtube-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the three signed YouTube fixtures" >&2; exit 2; }
        compile -D AER_YOUTUBE_EXTENSION_TESTING "${runtime[@]}" Tests/StoreYouTubeMenuTests.swift -o "$d/youtube-menus"
        "$d/youtube-menus" "$2" Unhook Improve
        app="$d/AmbientFixture.app"
        mkdir -p "$app/Contents/MacOS"
        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.aer.isolated-ambient-fixture</string><key>CFBundleExecutable</key><string>fixture</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$app/Contents/Info.plist"
        compile "${runtime[@]}" Tests/StoreAmbientVideoTests.swift -o "$app/Contents/MacOS/fixture"
        codesign --force --sign - "$app"
        "$app/Contents/MacOS/fixture" "$2"
        exit
        ;;
    --subtitle-fixtures)
        # Shows a brief visible WebKit window; media, caption and profiles are synthetic.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply signed Substital and Subby fixtures" >&2; exit 2; }
        app="$d/SubtitlesFixture.app"
        mkdir -p "$app/Contents/MacOS"
        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.aer.isolated-subtitle-fixture</string><key>CFBundleExecutable</key><string>fixture</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$app/Contents/Info.plist"
        compile -D AER_SUBTITLE_EXTENSION_TESTING "${runtime[@]}" Tests/StoreLocalSubtitleTests.swift -o "$app/Contents/MacOS/fixture"
        codesign --force --sign - "$app"
        "$app/Contents/MacOS/fixture" "$2"
        exit
        ;;
    --utility-fixtures)
        # Opt-in: four audited Chrome packages; isolated WebKit, synthetic content, local sink.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the four signed utility fixtures" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreUtilityTests.swift -o "$d/utilities"
        "$d/utilities" "$2"
        exit
        ;;
    --basic-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed uBO Lite fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreBasicTests.swift -o "$d/basic"
        python3 Tests/StoreDomainFilterProxy.py "$d/basic" "$2" --basic
        exit
        ;;
    --image-compiler-fixtures)
        # Offline unless explicitly selecting an official StoreTransfer refresh.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the pinned uBO Lite fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreImageCompilerTests.swift -o "$d/image-compiler"
        python3 Tests/StoreDomainFilterProxy.py "$d/image-compiler" "$2" --image-compiler
        exit
        ;;
    --offscreen-worker-fixtures)
        # Opt-in only: audited package, disposable worker, no browsing profile or native messaging.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the pinned uBO Lite fixture directory" >&2; exit 2; }
        compile -D AER_OFFSCREEN_WORKER "${runtime[@]}" Tests/StoreOffscreenTests.swift \
            Tests/StoreOffscreenWorker.swift -o "$d/offscreen-worker"
        python3 Tests/StoreDomainFilterProxy.py "$d/offscreen-worker" "$2" --only-worker
        exit
        ;;
    --offscreen-fixtures)
        # Offline, hash-pinned compiler diagnostic, not the installed PGL filter mode.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the reviewed uBO Lite 2026.1210.1510 fixture directory" >&2; exit 2; }
        compile Sources/ContentBlocker.swift Tests/StoreOffscreenTests.swift -o "$d/offscreen"
        "$d/offscreen" "$2"
        exit
        ;;
    --selection-fixtures)
        # Explicit HTTPS opt-in: only a synthetic selected word and its translation.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed store fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreSelectionTests.swift -o "$d/selection"
        "$d/selection" "$2" | tee "$d/selection.log"
        grep -q "^PASS: original Translate result" "$d/selection.log"
        exit
        ;;
    --panel-account-fixtures)
        # Explicit HTTPS opt-in: original sign-in view, no submitted credentials.
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed panel fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StorePanelAccountTests.swift -o "$d/account"
        "$d/account" "$2" | tee "$d/account.log"
        grep -q "^PASS: disabling the extension" "$d/account.log"
        exit
        ;;
    --eyedropper-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed Eye Dropper fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreEyeDropperTests.swift -o "$d/eye-dropper"
        "$d/eye-dropper" "$2"
        exit
        ;;
    --savvy-panel-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed Savvy Time fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreSavvyPanelTests.swift -o "$d/savvy-panel"
        "$d/savvy-panel" "$2"
        exit
        ;;
    --panel-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed panel fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreSidePanelTests.swift -o "$d/panels"
        "$d/panels" "$2"
        exit
        ;;
    --filter-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed fixture directory" >&2; exit 2; }
        compile "${runtime[@]}" Tests/StoreDomainFilterTests.swift -o "$d/filters"
        python3 Tests/StoreDomainFilterProxy.py "$d/filters" "$2"
        exit
        ;;
    --review-matrix|--batch-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed fixture directory" >&2; exit 2; }
        if [[ "$1" == "--review-matrix" ]]; then
            # Inspect verified packages; cancel every consent sheet before loading.
            compile "${runtime[@]}" Tests/StoreReviewMatrix.swift -o "$d/matrix"
            "$d/matrix" "$2"
        else
            # Explicit network opt-in: public example.org/example.com probes
            # plus the three public YouTube packages in isolated WebKit stores.
            compile "${runtime[@]}" Tests/StoreWebRequestScopeTests.swift -o "$d/requests"
            "$d/requests"
            compile "${runtime[@]}" Tests/StoreAcceptedBatchTests.swift -o "$d/youtube"
            "$d/youtube" "$2"
            compile "${runtime[@]}" Tests/StoreCommandTests.swift -o "$d/commands"
            "$d/commands" "$2"
        fi
        exit
        ;;
    --store-fixtures)
        [[ $# == 2 && -d "$2" ]] || { echo "Supply the signed fixture directory" >&2; exit 2; }
        compile Sources/WebExtensionPolicy.swift Tests/StorePackageCompatibilityTests.swift -o "$d/packages"
        "$d/packages" "$2"
        compile "${runtime[@]}" Tests/StoreOnDemandTests.swift -o "$d/click"
        "$d/click" "$2"
        exit
        ;;
    --translate-smoke-ru)
        # Real network request for "hello". Requires Russian UI locale.
        compile "${runtime[@]}" Tests/StorePopupOnlyTests.swift -o "$d/translate"
        "$d/translate"
        exit
        ;;
esac
compile Sources/ExtensionToolbarPhase.swift Tests/ExtensionToolbarTests.swift -o "$d/toolbar"
"$d/toolbar"
compile Tests/WebExtensionInstallerTests.swift -o "$d/installer"
if (( $# )) && [[ -d "$1" ]]; then
    # Directory of unmodified public CRX3 files named by their extension ID.
    "$d/installer"
    compile "${runtime[@]}" Tests/ExtensionCompatibilityTests.swift -o "$d/compatibility"
    "$d/compatibility" "$1"
    exit
fi
"$d/installer" "$@"
if (( $# )); then
    compile "${runtime[@]}" Tests/WebExtensionRuntimeTests.swift -o "$d/runtime"
    "$d/runtime" "$1"
fi
