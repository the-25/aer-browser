<p align="center">
  <a href="https://aer.beauty/"><img src="site/media/aer.svg" width="84" alt="aer."></a>
</p>

<h1 align="center">A breath of fresh aer.</h1>

<p align="center">A free, open-source browser for Mac. Built with Swift and WebKit.</p>

<p align="center">
  <strong><a href="https://github.com/the-25/aer-browser/releases/latest">Download for Mac</a></strong>
  &nbsp; · &nbsp; <a href="https://aer.beauty/">Website</a>
  &nbsp; · &nbsp; <a href="https://aer.beauty/releases">Updates</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="site/img/dive.jpg">
    <img src="site/img/summer.jpg" width="100%" alt="A new tab in aer. with a custom wallpaper and a translucent tab bar">
  </picture>
</p>

## Install

The beta runs on **Apple silicon Macs with macOS 14 or later**. Download the DMG from the [latest release](https://github.com/the-25/aer-browser/releases/latest), verify its checksum, then drag aer. into Applications.

Apple hasn’t notarized the beta yet. If macOS blocks the first launch, follow the [installation guide](https://aer.beauty/install).

## Browsing with aer.

- **Tabs** — Keep them on top or move them to either side. Pinch to see all your tabs at once.
- **Spaces** — Switch between sets of open and pinned tabs for different projects.
- **Split View** — Open two pages side by side and drag the divider to resize them.
- **New Tab** — Pick a wallpaper or bring your own. Search tabs, bookmarks and history from one field.

[Explore the interactive demo](https://aer.beauty/#tour) · [Русское руководство](docs/guide.ru.md)

<details>
<summary>Privacy and beta limitations</summary>

History, bookmarks and settings stay on your Mac. WebKit manages site data, and macOS Keychain stores saved passwords. Private windows use a separate temporary session. Built-in content blocking supports per-site exceptions.

There’s no account, telemetry or cloud sync. Passkeys are unavailable. Selected Chrome Web Store extensions work on macOS 15.4 or later.

[Privacy policy](https://aer.beauty/privacy)

</details>

## Requirements and build

On an Apple silicon Mac running macOS 14 or later, install Xcode and stable Rust. From the repository root, run

```sh
bash scripts/build.sh
```

The build is saved to `build/aer.app`. SwiftUI and AppKit provide the interface. The Rust core handles SQLite storage through a C ABI.

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
