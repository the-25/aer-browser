#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 1 && -d "$1" ]] || { echo "Supply the signed Dark Reader fixture directory" >&2; exit 2; }
mkdir -p .build/tests .build/module-cache
d="$(mktemp -d "$PWD/.build/tests/web-style.XXXXXX")"
xcrun swiftc -swift-version 5 -whole-module-optimization -parse-as-library -D AER_STYLE_EXTENSION_TESTING \
  -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
  Tests/TestSupport.swift Sources/WebExtension{Package,ImageCompiler,DomainFilters,SidePanel,PanelAccount,Transfer,Policy,Interaction,Library}.swift \
  Sources/ContentBlocker.swift Sources/AerLocalization.swift Tests/StoreStyleScopeTests.swift -o "$d/styles"
"$d/styles" "$1"
