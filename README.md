<p align="center">
  <img src="site/media/apple-touch-icon.png" alt="aer. app icon" width="96">
</p>

<h1 align="center">aer.</h1>

<p align="center">A small native browser for Apple Silicon Macs.</p>

<p align="center">
  <a href="https://github.com/the-25/aer-browser/releases/latest"><img src="https://img.shields.io/badge/Download-DMG-273832" alt="Download DMG"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-42564d" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-42564d" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/License-MIT-42564d" alt="MIT License">
  <img src="https://img.shields.io/badge/Status-Beta-66563a" alt="Beta">
</p>

<p align="center">
  <img src="docs/aer-start-page.png" alt="The aer. new tab page with its centered address bar" width="1000">
</p>

<p align="center"><a href="https://aer-browser.pages.dev/#demo">Watch the demo</a></p>

## What it is

aer. is a native macOS browser built with Swift and the system WebKit. It gives you spaces for different sets of tabs and a split view for keeping several pages in one window.

## Features

- **Spaces.** Keep separate sets of regular and pinned tabs.
- **Tab Overview.** See your tabs at a glance and switch between them with a pinch or a keyboard shortcut.
- **Saved tab sets.** Set tabs aside for later without closing them.
- **Split view.** View pages side by side and resize each pane.
- **Address bar search.** Find open tabs, bookmarks, and history in one place.
- **Browser import.** Bring over supported data during setup or through **Settings → General → Import from another browser…**.
- **Private windows.** Browse in a temporary session separate from the regular profile.
- **Content blocking.** Use built-in blocking for selected ads and trackers, with per-site exceptions.
- **Tab sleep.** Unload inactive tabs to free memory and reload them when selected.
- **Wallpapers.** Choose a built-in background or use your own image on the new tab page.

## Install

Download the DMG from [Releases](https://github.com/the-25/aer-browser/releases/latest). The beta is **not notarized**. See the [installation guide](https://aer-browser.pages.dev/install) for first-launch steps and checksum verification.

## Screenshots

![The aer. new tab page with a forest wallpaper](docs/aer-forest-wallpaper.png)

## Architecture

```mermaid
flowchart LR
    UI["SwiftUI / AppKit"]
    UI --> Web["WKWebView"]
    UI -->|"C ABI"| Core["Rust core"]
    Core --> Store["SQLite"]
    UI --> Credentials["Keychain"]
```

## Privacy

History, settings, bookmarks, and tabs stay in local SQLite. WebKit stores site data on the Mac, and saved passwords stay in Keychain. aer. has no account, cloud sync, or telemetry. [Privacy policy](https://aer-browser.pages.dev/privacy)

## Limitations

This is a beta. Sync and passkeys are unavailable. Selected Chrome Web Store extensions work on macOS 15.4 or later; not every extension is supported. The beta is distributed without Apple notarization.

## Requirements and build

macOS 14 or later on an Apple Silicon Mac. Building requires Xcode and stable Rust.

```sh
bash scripts/build.sh
```

The build is saved to `build/aer.app`.

## Contributing

See the [contribution guide](CONTRIBUTING.md) for issues, pull requests, and tests. Report security issues through the [security policy](SECURITY.md).

## License

Copyright © 2026 the-25. Licensed under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).

[Website](https://aer-browser.pages.dev/) · [Русское руководство](docs/guide.ru.md)
