#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
AER_DOWNLOAD_SERVER_PID=""
AER_DOWNLOAD_PORT_FILE=""
cleanup_download_fixture() {
    if [ -n "$AER_DOWNLOAD_SERVER_PID" ]; then
        kill "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null || true
        wait "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null || true
        AER_DOWNLOAD_SERVER_PID=""
    fi
    if [ -n "$AER_DOWNLOAD_PORT_FILE" ]; then
        rm -f "$AER_DOWNLOAD_PORT_FILE"
        AER_DOWNLOAD_PORT_FILE=""
    fi
}
trap cleanup_download_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$AER_CARGO" test --manifest-path core/Cargo.toml --locked
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
mkdir -p .build/tests .build/module-cache
compile_swift() {
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$AER_ROOT/.build/module-cache" -target "$(uname -m)-apple-macos14.0" Tests/TestSupport.swift Sources/AerLocalization.swift "$@"
}
compile_bridge() {
    compile_swift Sources/SplitLayout.swift "$@" -import-objc-header core/include/aer_core.h \
        -L core/target/release -laer_core -lsqlite3 -liconv -framework Security
}
compile_swift Sources/Models.swift Sources/DownloadHistory.swift Sources/AddressResolver.swift Tests/AddressResolverTests.swift -o .build/tests/address-tests
.build/tests/address-tests
compile_swift Sources/BrowserImport.swift Tests/BrowserImportTests.swift \
    -lsqlite3 -o .build/tests/import-reader-tests
.build/tests/import-reader-tests
compile_swift Sources/BrowserImport.swift Sources/BrowserImportSources.swift Tests/BrowserImportSourcesTests.swift \
    -lsqlite3 -o .build/tests/import-sources-tests
.build/tests/import-sources-tests
compile_swift Sources/Models.swift Sources/DownloadHistory.swift Sources/AddressResolver.swift Sources/Theme.swift Sources/KeyboardShortcuts.swift Tests/LocalizationTests.swift -framework AppKit -framework SwiftUI -o .build/tests/localization-tests
.build/tests/localization-tests
compile_swift Sources/Theme.swift Sources/AddressField.swift Tests/AddressFieldTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/field-tests
.build/tests/field-tests
compile_swift Sources/Theme.swift Sources/AerIcon.swift Sources/AddressField.swift Sources/SearchMorph.swift Tests/SearchMorphTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/morph-tests
.build/tests/morph-tests
bash scripts/test-search-loading.sh
bash scripts/test-spaces.sh
compile_swift Sources/Theme.swift Sources/ToolbarMenu.swift Tests/ToolbarMenuTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/menu-tests
.build/tests/menu-tests
compile_bridge Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Theme.swift Sources/AerIcon.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/DownloadsView.swift Sources/DownloadShelf.swift Tests/DownloadArrivalTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -framework QuartzCore -o .build/tests/download-arrival-tests
.build/tests/download-arrival-tests
compile_bridge Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Theme.swift Sources/AerIcon.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/DownloadsView.swift Tests/DownloadsViewTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/downloads-view-tests
.build/tests/downloads-view-tests
compile_swift Sources/Theme.swift Sources/AerIcon.swift Sources/AddressField.swift Sources/CopyLinkButton.swift Tests/CopyLinkButtonTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/copy-button-tests
.build/tests/copy-button-tests
compile_swift Sources/Models.swift Sources/DownloadHistory.swift Sources/Theme.swift Sources/AerIcon.swift Sources/WelcomeView.swift Tests/WelcomeViewTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/welcome-tests
.build/tests/welcome-tests
compile_bridge Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Tests/CoreBridgeTests.swift -o .build/tests/bridge-tests
.build/tests/bridge-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/BrowserStateTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/state-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/TabLinkCopyTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/tab-link-copy-tests
.build/tests/tab-link-copy-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/ClosedTabsTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/closed-tabs-tests
.build/tests/closed-tabs-tests
.build/tests/state-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/SplitViewModelTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/split-model-tests
.build/tests/split-model-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/BrowserStorageRecoveryTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/storage-recovery-tests
.build/tests/storage-recovery-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/BrowserSetupTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/setup-tests
.build/tests/setup-tests
bash scripts/test-import-access.sh
bash scripts/test-broad-import.sh
bash scripts/test-import-tabs.sh
bash scripts/test-import-secrets.sh
bash scripts/test-browser-migration.sh
bash scripts/test-migration-apply.sh
bash scripts/test-universal-import-ui.sh
bash scripts/test-password-store.sh
bash scripts/test-password-manager.sh
bash scripts/test-password-autofill.sh
bash scripts/test-password-private-lifecycle.sh
bash scripts/test-page-find.sh
bash scripts/test-page-printing.sh
bash scripts/test-page-tools.sh
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift Sources/Theme.swift Sources/AerIcon.swift Sources/TabsDrawer.swift Tests/TabsDrawerTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/drawer-tests
.build/tests/drawer-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/Theme.swift Sources/SplitPlacement.swift Sources/TabDrag.swift Tests/TabDragTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/drag-tests
.build/tests/drag-tests
compile_swift Sources/Models.swift Sources/DownloadHistory.swift Sources/SplitLayout.swift Tests/SplitLayoutPersistenceTests.swift -o .build/tests/split-layout-persistence-tests
.build/tests/split-layout-persistence-tests
bash scripts/test-session-reliability.sh
bash scripts/test-scroll-session.sh
bash scripts/test-scroll-closing.sh
bash scripts/test-auth-session.sh
bash scripts/test-browser-publications.sh
bash scripts/test-content-blocker.sh
bash scripts/test-content-blocking-integration.sh
bash scripts/test-tab-memory-reader.sh
bash scripts/test-tab-memory.sh
bash scripts/test-tab-hover.sh
compile_swift Sources/Models.swift Sources/DownloadHistory.swift Sources/SplitLayout.swift Sources/Theme.swift Sources/SplitPlacement.swift Tests/SplitPlacementTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/split-placement-tests
.build/tests/split-placement-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/Theme.swift Sources/AerIcon.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift Tests/SplitWebContentTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/split-content-tests
.build/tests/split-content-tests
compile_bridge -D AER_LAYOUT_TESTING Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift Sources/Theme.swift Sources/AerIcon.swift Sources/SearchMorph.swift Sources/CopyLinkButton.swift Sources/ToolbarMenu.swift Sources/TabsDrawer.swift Sources/TabHover.swift Sources/PinnedTabsResize.swift Sources/TabStrip.swift Sources/SplitPlacement.swift Sources/TabDrag.swift Sources/TabsPopupLayout.swift Sources/PinnedHeaderLayout.swift Sources/KeyboardShortcuts.swift Sources/WelcomeView.swift Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift Sources/DownloadsView.swift Sources/DownloadShelf.swift Sources/PageZoomControl.swift Sources/DefaultBrowser.swift Sources/PasswordViews.swift Sources/PageFindView.swift Sources/TabOverviewPinch.swift Sources/TabOverviewLayout.swift Sources/TabOverviewHost.swift Sources/TabOverviewStage.swift Sources/GlassMaterial.swift Sources/TabOverview.swift Sources/AerUI.swift Tests/TabsPopupLayoutTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/popup-layout-tests
.build/tests/popup-layout-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift Sources/Theme.swift Sources/AerIcon.swift Sources/SearchMorph.swift Sources/CopyLinkButton.swift Sources/ToolbarMenu.swift Sources/TabsDrawer.swift Sources/TabHover.swift Sources/PinnedTabsResize.swift Sources/TabStrip.swift Sources/SplitPlacement.swift Sources/TabDrag.swift Sources/TabsPopupLayout.swift Sources/PinnedHeaderLayout.swift Sources/KeyboardShortcuts.swift Sources/WelcomeView.swift Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift Sources/DownloadsView.swift Sources/DownloadShelf.swift Sources/PageZoomControl.swift Sources/DefaultBrowser.swift Sources/PasswordViews.swift Sources/PageFindView.swift Sources/TabOverviewPinch.swift Sources/TabOverviewLayout.swift Sources/TabOverviewHost.swift Sources/TabOverviewStage.swift Sources/GlassMaterial.swift Sources/TabOverview.swift Sources/AerUI.swift Tests/DownloadShelfTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/download-shelf-tests
.build/tests/download-shelf-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift Sources/Theme.swift Sources/AerIcon.swift Sources/SearchMorph.swift Sources/CopyLinkButton.swift Sources/ToolbarMenu.swift Sources/TabsDrawer.swift Sources/TabHover.swift Sources/PinnedTabsResize.swift Sources/TabStrip.swift Sources/SplitPlacement.swift Sources/TabDrag.swift Sources/TabsPopupLayout.swift Sources/PinnedHeaderLayout.swift Sources/KeyboardShortcuts.swift Sources/WelcomeView.swift Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift Sources/DownloadsView.swift Sources/DownloadShelf.swift Sources/PageZoomControl.swift Sources/DefaultBrowser.swift Sources/PasswordViews.swift Sources/PageFindView.swift Sources/TabOverviewPinch.swift Sources/TabOverviewLayout.swift Sources/TabOverviewHost.swift Sources/TabOverviewStage.swift Sources/GlassMaterial.swift Sources/TabOverview.swift Sources/AerUI.swift Tests/WelcomeSearchIntegrationTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/welcome-search-tests
.build/tests/welcome-search-tests
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/AddressField.swift Sources/Theme.swift Sources/AerIcon.swift Sources/SearchMorph.swift Sources/CopyLinkButton.swift Sources/ToolbarMenu.swift Sources/TabsDrawer.swift Sources/TabHover.swift Sources/PinnedTabsResize.swift Sources/TabStrip.swift Sources/SplitPlacement.swift Sources/TabDrag.swift Sources/TabsPopupLayout.swift Sources/PinnedHeaderLayout.swift Sources/KeyboardShortcuts.swift Sources/WelcomeView.swift Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Sources/SplitWebContent.swift Sources/SplitPaneDragHandle.swift Sources/DownloadsView.swift Sources/DownloadShelf.swift Sources/PageZoomControl.swift Sources/DefaultBrowser.swift Sources/PasswordViews.swift Sources/PageFindView.swift Sources/TabOverviewPinch.swift Sources/TabOverviewLayout.swift Sources/TabOverviewHost.swift Sources/TabOverviewStage.swift Sources/GlassMaterial.swift Sources/TabOverview.swift Sources/AerUI.swift Tests/SplitDragIntegrationTests.swift \
    -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/split-root-tests
.build/tests/split-root-tests
mkdir -p .build/tests/DownloadsTests.app/Contents/MacOS
cp Resources/Info.plist .build/tests/DownloadsTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' .build/tests/DownloadsTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.download-tests' .build/tests/DownloadsTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer download checks' .build/tests/DownloadsTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer download checks' .build/tests/DownloadsTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable download-checks' .build/tests/DownloadsTests.app/Contents/Info.plist
compile_bridge Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/DownloadsTests.swift \
    -framework AppKit -framework WebKit -o .build/tests/DownloadsTests.app/Contents/MacOS/download-checks
AER_DOWNLOAD_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/download-port.XXXXXX")"
python3 Tests/download_server.py "$AER_DOWNLOAD_PORT_FILE" > .build/tests/download-server.log 2>&1 &
AER_DOWNLOAD_SERVER_PID=$!
for _ in $(seq 1 50); do
    if [ -s "$AER_DOWNLOAD_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_DOWNLOAD_PORT_FILE" ]; then
    printf '%s\n' 'Download fixture did not start. See .build/tests/download-server.log.' >&2
    exit 1
fi
.build/tests/DownloadsTests.app/Contents/MacOS/download-checks "$(cat "$AER_DOWNLOAD_PORT_FILE")"
cleanup_download_fixture
bash scripts/test-context-downloads.sh
bash scripts/test-download-recovery.sh
bash scripts/test-navigation.sh
bash scripts/test-site-icon-persistence.sh

bash scripts/test-zoom.sh
bash scripts/test-scroll-zoom.sh
bash scripts/test-tab-overview.sh

bash scripts/test-default-browser.sh
bash scripts/test-external-urls.sh
bash scripts/test-external-launch.sh

bash scripts/test-tab-sleep-activity.sh
bash scripts/test-tab-sleep.sh

bash scripts/test-private-browsing.sh
bash scripts/test-private-windows.sh

bash scripts/test-tab-commands.sh
bash scripts/test-tab-shortcuts.sh

bash scripts/test-settings-window.sh

bash scripts/test-site-controls.sh

bash scripts/test-fullscreen.sh

bash scripts/test-tab-lifecycle.sh

bash scripts/test-permission-save.sh

bash scripts/test-media-origins.sh

bash scripts/test-website-popups.sh
bash scripts/test-website-dialogs.sh

# Saved common tabs and direct management/extraction of their physical panes.
bash scripts/test-split-groups.sh
bash scripts/test-split-pane-actions.sh
bash scripts/test-split-pane-drag.sh
bash scripts/test-direct-pane-placement.sh
bash scripts/test-pane-animation.sh
bash scripts/test-tab-insertion-gap.sh
bash scripts/test-tab-drop-release.sh
bash scripts/test-tab-drag-tracking.sh
bash scripts/test-tab-drag-nested-tracking.sh
bash scripts/test-tab-drag-native-controls.sh
bash scripts/test-tab-motion.sh
bash scripts/test-tab-selection-motion.sh
bash scripts/test-pinned-tabs-resize.sh
bash scripts/test-browser-chrome.sh
