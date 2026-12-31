<p align="center"><a name="aer-top"></a>
  <a href="https://aer.beauty/"><img src="site/media/aer.svg" width="72" alt="aer."></a>
</p>

<h1 align="center">A breath of fresh aer.</h1>

<p align="center">A native, open-source browser for Mac.</p>

<p align="center">
  <strong><a href="https://github.com/the-25/aer-browser/releases/latest">Download for Mac</a></strong>
  &nbsp; · &nbsp; <a href="https://aer.beauty/">aer.beauty</a>
  &nbsp; · &nbsp; <a href="https://aer.beauty/releases">Updates</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="site/img/dive.jpg">
    <img src="site/img/summer.jpg" width="100%" alt="A new tab in aer. with a custom wallpaper and a translucent tab bar">
  </picture>
</p>

<p align="center"><sub>Apple silicon · macOS 14+ · Free beta</sub></p>

Keep tabs on top or along either side. Give each Space its own wallpaper, from a photo to a looping video. Shift-click a link to preview it, then drag it to the edge to open it in Split View.

**First launch** · Apple hasn’t notarized this beta yet. [Verify and install aer.](https://aer.beauty/install)

## Requirements and build

Install Xcode and stable Rust on an Apple silicon Mac running macOS 14 or later. Run `bash scripts/build.sh` from the repository root to build `build/aer.app`.

<details>
<summary>Privacy and beta limitations</summary>

History and bookmarks stay on your Mac. WebKit manages site data. Saved passwords go in Keychain. There’s no account, telemetry or cloud sync.

If a regular window cannot resolve an HTTPS site, aer. retries once using encrypted DNS with Cloudflare as the fallback resolver. Cloudflare may receive the hostname. The route applies to that host and its www address until the window closes. Private windows and connections with a configured system proxy skip this retry.

Passkeys are unavailable. Selected Chrome Web Store extensions work on macOS 15.4 or later. [Privacy policy](https://aer.beauty/privacy)

</details>

<p align="center">
  <a href="docs/guide.ru.md">Русское руководство</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="LICENSE">MIT License</a> ·
  <a href="THIRD_PARTY_NOTICES.md">Notices</a>
</p>

<a href="#aer-top"><img src="docs/assets/github/peek.svg" width="100%" alt="Back to the top"></a>
