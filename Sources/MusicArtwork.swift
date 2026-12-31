#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import AppKit

/// Only the matching service can request its public image CDN. SiteIconLoader
/// bounds the transfer, follows same-origin redirects only and sends no cookies.
@MainActor enum MusicArtwork {
    private static let cache = NSCache<NSURL, NSImage>()

    static func allowedURL(_ raw: String, origin: String) -> URL? {
        guard raw.utf8.count <= 2048, let url = URL(string: raw), url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return nil }
        let domains: [String]
        switch origin.lowercased() {
        case "youtube.com", "www.youtube.com", "music.youtube.com", "m.youtube.com":
            domains = ["ytimg.com", "lh3.googleusercontent.com"]
        case "open.spotify.com": domains = ["scdn.co", "spotifycdn.com", "spotifycdn.net"]
        case "music.yandex.ru", "music.yandex.com", "music.yandex.kz", "music.yandex.by":
            domains = ["music-avatars.music.yandex.net", "avatars.yandex.net", "avatars.mds.yandex.net", "avatars.yandex.ru"]
        case "vk.com", "vk.ru", "m.vk.com", "m.vk.ru", "music.vk.com", "music.vk.ru":
            domains = ["vkuserphoto.ru", "userapi.com", "vkuseraudio.net", "vk-cdn.net", "vkuseraudio.ru", "vk-cdn.com"]
        case "soundcloud.com", "www.soundcloud.com": domains = ["sndcdn.com"]
        default: return nil
        }
        return domains.contains { host == $0 || host.hasSuffix("." + $0) } ? url : nil
    }

    static func load(_ url: URL) async -> NSImage? {
        if let image = cache.object(forKey: url as NSURL) { return image }
        guard let image = await SiteIconLoader.loadArtworkThumbnail(url) else { return nil }
        cache.countLimit = 32
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}
#endif
