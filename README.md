# aer.

aer. is a native macOS browser built with Swift, system WebKit, and a Rust core.

![The aer. new tab page](docs/aer-new-tab.png)

## Features

- Search open tabs, bookmarks, and history from the address bar.
- Organize tabs in spaces and view multiple pages in one window.
- Use private windows, built-in content blocking, and site controls.
- Import browsing data from supported browsers during first-time setup.

To import again, go to **Settings → General → Import from another browser…**. The browser picker opens in a dedicated **Import** tab.

## Install

Download the latest DMG from Releases. The beta is not notarized. See the [install guide](https://aer-browser.pages.dev/install).

## Requirements and build

macOS 14 or later on an Apple Silicon Mac. Building requires Xcode and stable Rust.

```sh
bash scripts/build.sh
```

The build is saved to `build/aer.app`.

[Website](https://aer-browser.pages.dev/) · [Releases](https://github.com/the-25/aer-browser/releases) · [Русское руководство](docs/guide.ru.md)

## License

Copyright © 2026 the-25. Licensed under the [MIT License](LICENSE).
See [third-party notices](THIRD_PARTY_NOTICES.md).
