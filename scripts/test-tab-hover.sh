#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
AER_HOVER_MODE="${1:-}"
case "$AER_HOVER_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_HOVER_BINARY="$AER_ROOT/.build/tests/tab-hover-tests"
if [[ "$AER_HOVER_MODE" != --run-only ]]; then
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p .build/tests .build/tab-hover-module-cache
    AER_HOVER_SOURCES=(Tests/TabHoverTests.swift)
    if [[ -f Sources/TabHover.swift ]]; then AER_HOVER_SOURCES+=(Sources/TabHover.swift); fi
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-hover-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift \
        Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift \
        Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift \
        Sources/Theme.swift Sources/AerIcon.swift Sources/SearchMorph.swift Sources/CopyLinkButton.swift \
        Sources/ToolbarMenu.swift Sources/TabsDrawer.swift Sources/PinnedTabsResize.swift Sources/TabStrip.swift Sources/SplitPlacement.swift \
        Sources/TabDrag.swift Sources/TabsPopupLayout.swift Sources/PinnedHeaderLayout.swift Sources/KeyboardShortcuts.swift \
        Sources/WelcomeView.swift Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift \
        Sources/DownloadsView.swift Sources/DownloadShelf.swift Sources/PageZoomControl.swift Sources/DefaultBrowser.swift \
        Sources/PasswordViews.swift Sources/PageFindView.swift Sources/TabOverviewPinch.swift Sources/TabOverviewLayout.swift Sources/TabOverviewHost.swift Sources/TabOverviewStage.swift Sources/GlassMaterial.swift Sources/TabOverview.swift Sources/AerUI.swift "${AER_HOVER_SOURCES[@]}" \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_HOVER_BINARY"
fi
if [[ "$AER_HOVER_MODE" != --compile-only ]]; then "$AER_HOVER_BINARY"; fi
