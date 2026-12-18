#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import Foundation

enum TabOverviewLabels {
    private static let siteNames = [
        "apple.com": "Apple",
        "chatgpt.com": "ChatGPT",
        "github.com": "GitHub",
        "google.com": "Google",
        "instagram.com": "Instagram",
        "reddit.com": "Reddit",
        "t.me": "Telegram",
        "twitch.tv": "Twitch",
        "vk.com": "VK",
        "x.com": "X",
        "yandex.ru": "Яндекс",
        "youtu.be": "YouTube",
        "youtube.com": "YouTube"
    ]

    static func title(url: URL?, fallback: String) -> String {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return fallback }

        // Foundation extracts the host without credentials, ports, or paths and keeps IDN hosts in ASCII.
        let domain = host.hasPrefix("www.") && host.count > 4 ? String(host.dropFirst(4)) : host
        return siteNames[domain] ?? domain
    }
}
#endif
