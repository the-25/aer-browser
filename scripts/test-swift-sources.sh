# Shared source closures for native test executables. Source from the checkout root.
# Use the SDK of the selected developer tools. The system Python launcher can
# pass the Command Line Tools SDK to child processes even when Xcode is selected,
# which makes the Swift driver look for Xcode macros in the wrong location.
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT

# AerLocalization and SplitLayout are provided by the existing bridge harnesses.
AER_BROWSER_MODEL_SOURCES=(
    Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift
    Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift
    Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift
    Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift
    Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift
    Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift
    Sources/WebPage.swift Sources/SiteIcon.swift Sources/Theme.swift
    Sources/HomeBackground.swift Sources/SavedTabSets.swift
    Sources/AerIcon.swift Sources/PolarNight.swift Sources/Pearl.swift Sources/SatinRibbon.swift
)

# The mounted toolbar/shelf is coupled to BrowserRootView's environment keys;
# compile these integration fixtures against the app, not hand-picked UI files.
compile_aer_app_test() {
    local cache="$1"
    shift
    xcrun swiftc -swift-version 5 -parse-as-library -whole-module-optimization \
        -D AER_EXTERNAL_LINK_TESTING -module-cache-path "$cache" -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift "$@" \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security
}
