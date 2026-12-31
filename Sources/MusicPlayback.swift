#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import AppKit
import Combine
import WebKit

struct MusicTrack {
    let title: String
    let artist: String
    let playing: Bool
    let duration: Double
    var position: Double
    var artwork: NSImage?
    let canPrevious: Bool
    let canNext: Bool
    let canSeek: Bool
}

/// Local to one browser window. Time updates only wake the island, never BrowserModel.
@MainActor final class MusicPlayback: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published private(set) var track: MusicTrack?
    var loadArtwork: @MainActor (URL) async -> NSImage? = MusicArtwork.load
    private struct Source {
        weak var view: WKWebView?
        var song: MusicTrack
        var artworkURLs: [URL]
        var request: Task<Void, Never>?
        var pendingSeek: (id: UUID, target: Double)?

        // Keep the actual WebKit position for recovery if the site rejects a seek.
        var displayedSong: MusicTrack {
            var result = song
            if let pendingSeek { result.position = pendingSeek.target }
            return result
        }
    }
    // Most recently started source first. Keep paused tracks available for resume.
    private var sources: [Source] = []
    // Browsing players is independent of which tab most recently started audio.
    private weak var selection: WKWebView?
    var sourceCount: Int { sources.count }

    func isPlaying(in view: WKWebView) -> Bool {
        sources.contains { $0.view === view && $0.song.playing }
    }

    var sourceIndex: Int {
        guard let selection else { return 0 }
        return sources.firstIndex { $0.view === selection } ?? 0
    }
    private var selectedView: WKWebView? { selection ?? sources.first?.view }

    func sourceTitle(_ index: Int) -> String? {
        guard sources.indices.contains(index) else { return nil }
        let song = sources[index].song
        return [song.title, song.artist].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func selectSource(_ index: Int) {
        guard sources.indices.contains(index), let view = sources[index].view else { return }
        selection = view
        track = sources[index].displayedSong
    }

    func openSource() {
        (selectedView?.navigationDelegate as? WebPage)?.activateMusicSource()
    }

    private static let world = WKContentWorld.world(name: "aer.music")
    private static let name = "aerMusic"

    func install(on view: WKWebView) {
        let controller = view.configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.detachedAudio, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: .page))
        controller.add(self, contentWorld: Self.world, name: Self.name)
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: Self.world))
    }

    func detach(_ view: WKWebView) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.name, contentWorld: Self.world)
        clear(view)
    }

    func clear(_ view: WKWebView) {
        let count = sources.count
        if selection === view { selection = nil }
        sources.removeAll { source in
            guard source.view == nil || source.view === view else { return false }
            source.request?.cancel()
            return true
        }
        if count != sources.count { track = sources.isEmpty ? nil : sources[sourceIndex].displayedSong }
    }

    func toggle() {
        selectedView?.evaluateJavaScript("aerMusicControl()", in: nil, in: Self.world) { _ in }
    }

    func previous() {
        guard track?.canPrevious == true else { return }
        selectedView?.evaluateJavaScript("aerMusicControl('previous')", in: nil, in: Self.world) { _ in }
    }

    func next() {
        guard track?.canNext == true else { return }
        selectedView?.evaluateJavaScript("aerMusicControl('next')", in: nil, in: Self.world) { _ in }
    }

    func seek(to seconds: Double) {
        guard let view = selectedView, let track, track.canSeek, track.duration > 0, seconds.isFinite else { return }
        let offset = min(max(seconds, 0), track.duration)
        let id = UUID()
        let index = sourceIndex
        sources[index].pendingSeek = (id, offset)
        self.track = sources[index].displayedSong
        view.evaluateJavaScript("aerMusicControl(\(offset))", in: nil, in: Self.world) { _ in }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, let i = self.sources.firstIndex(where: { $0.pendingSeek?.id == id }) else { return }
            self.sources[i].pendingSeek = nil
            if i == self.sourceIndex { self.track = self.sources[i].song }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = message.webView,
              let info = message.body as? [String: Any] else { return }
        guard let title = info["title"] as? String, let artist = info["artist"] as? String,
              let playing = info["playing"] as? Bool, let duration = info["duration"] as? Double,
              let position = info["position"] as? Double else { clear(view); return }

        sources.removeAll { $0.view == nil }
        let index = sources.firstIndex { $0.view === view }
        let old = index.map { sources[$0] }
        guard playing || old != nil else { return }
        let origin = message.frameInfo.securityOrigin
        let urls = origin.protocol == "https" ? (info["images"] as? [String] ?? []).prefix(6).compactMap {
            MusicArtwork.allowedURL($0, origin: origin.host)
        } : []
        let changed = old?.artworkURLs != urls || old?.song.title != title || old?.song.artist != artist
        let inlineCover = (info["cover"] as? String).flatMap { jpeg -> NSImage? in
            guard !jpeg.isEmpty, let bytes = Data(base64Encoded: jpeg) else { return nil }
            return NSImage(data: bytes)
        }
        // Carry only this tab's last frame until the replacement resolves.
        // Time updates can repeat the same metadata while the request is running.
        let cover = inlineCover ?? old?.song.artwork
        let song = MusicTrack(title: title, artist: artist, playing: playing, duration: duration,
                              position: position, artwork: cover, canPrevious: info["previous"] as? Bool == true,
                              canNext: info["next"] as? Bool == true, canSeek: info["canSeek"] as? Bool == true)
        var source = Source(view: view, song: song, artworkURLs: urls, request: old?.request)
        // A timeupdate queued before mouse-up can arrive after the new target.
        if let old, let pending = old.pendingSeek, old.song.title == title, old.song.artist == artist,
           song.canSeek, duration >= pending.target, abs(position - pending.target) > 0.25 {
            source.pendingSeek = pending
        }
        if changed || inlineCover != nil {
            source.request?.cancel()
            source.request = nil
        }
        if changed && inlineCover == nil && (!urls.isEmpty || cover != nil) {
            source.request = Task { [weak self, weak view, loadArtwork] in
                // Some services publish the title before any artwork URLs.
                if urls.isEmpty {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
                var replacement: NSImage?
                for url in urls {
                    guard !Task.isCancelled else { return }
                    if let image = await loadArtwork(url) {
                        replacement = image
                        break
                    }
                }
                guard !Task.isCancelled, let self, let view,
                      let i = self.sources.firstIndex(where: { $0.view === view }),
                      self.sources[i].artworkURLs == urls else { return }
                self.sources[i].request = nil
                self.sources[i].song.artwork = replacement
                if i == self.sourceIndex { self.track = self.sources[i].displayedSong }
            }
        }
        if playing && old?.song.playing != true && selection !== view {
            selection = nil
            if let index { sources.remove(at: index) }
            sources.insert(source, at: 0)
        } else if let index {
            sources[index] = source
        } else { return }
        if selection == nil, !playing, let active = sources.firstIndex(where: { $0.song.playing }), active > 0 {
            sources.insert(sources.remove(at: active), at: 0)
        }
        if selectedView === view || index == 0 { track = sources[sourceIndex].displayedSong }
    }

    // Detached new Audio() players never bubble events to document. Pass only
    // the DOM node across WebKit worlds, leaving the native handler private.
    private static let detachedAudio = #"""
    (() => {
        if (location.protocol !== 'https:' ||
            !/^(music\.yandex\.(ru|com|by|kz)|((m|music)\.)?vk\.(ru|com)|open\.spotify\.com)$/.test(location.hostname)) return;
        if (/(^|\.)vk\.(ru|com)$/.test(location.hostname) && typeof navigator.mediaSession?.setActionHandler === 'function') {
            const session = navigator.mediaSession;
            const handlers = new Map();
            // VK registers its queue with Media Session even when no skip
            // controls are mounted. Preserve registration and removal.
            session.setActionHandler = new Proxy(session.setActionHandler, {
                apply(register, receiver, args) {
                    const result = Reflect.apply(register, receiver, args);
                    const [action, handler] = args;
                    if (receiver === session && (action === 'nexttrack' || action === 'previoustrack')) {
                        if (handler) handlers.set(action, handler);
                        else handlers.delete(action);
                        document.dispatchEvent(new Event('aer-' + action + (handler ? '-on' : '-off')));
                    }
                    return result;
                }
            });
            for (const action of ['nexttrack', 'previoustrack']) {
                document.addEventListener('aer-command-' + action, () => handlers.get(action)?.({action}));
            }
        }
        const seen = new WeakSet();
        const media = HTMLMediaElement.prototype;
        media.play = new Proxy(media.play, {
            apply(play, audio, args) {
                if (audio instanceof HTMLAudioElement && !audio.isConnected && !seen.has(audio)) {
                    seen.add(audio);
                    document.dispatchEvent(new MouseEvent('aer-detached-audio', {relatedTarget:audio}));
                }
                return Reflect.apply(play, audio, args);
            }
        });
    })();
    """#

    // Keep event capture and playback commands in a private WebKit content world.
    private static let script = #"""
    (() => {
        let current, lastTime = -Infinity, artworkKey, sentCover, remoteKey;
        const host = location.hostname;
        const youtube = ['youtube.com', 'www.youtube.com', 'music.youtube.com', 'm.youtube.com'].includes(host);
        const spotify = host === 'open.spotify.com';
        const yandex = ['music.yandex.ru', 'music.yandex.com', 'music.yandex.kz', 'music.yandex.by'].includes(host);
        const vk = ['vk.com', 'vk.ru', 'm.vk.com', 'm.vk.ru', 'music.vk.com', 'music.vk.ru'].includes(host);
        const soundcloud = ['soundcloud.com', 'www.soundcloud.com'].includes(host);
        const text = el => el?.textContent?.trim();
        const label = el => (el?.getAttribute('aria-label') || el?.title || el?.getAttribute('data-tooltip') || el?.querySelector('[aria-label]')?.getAttribute('aria-label') || text(el) || '').trim().replace(/\s+/g, ' ');
        const usable = el => !!el && !el.disabled && !el.form &&
            !el.closest('[hidden], [aria-hidden="true"], [aria-disabled="true"]');
        function playbackState(button) {
            if (/^(pause|пауза|приостановить|остановить|поставить на паузу)(?:$|[ ,(])/i.test(label(button))) return true;
            if (/^(play|resume|начать прослушивание|играть|воспроизвести|воспроизведение|слушать|включить|продолжить)(?:$|[ ,(])/i.test(label(button))) return false;
        }
        function time(s) {
            if (!s || !/^\d+:\d\d(:\d\d)?$/.test(s)) return 0;
            return s.split(':').reduce((total, n) => total * 60 + Number(n), 0);
        }
        const sessionActions = new Set();
        if (vk) for (const action of ['nexttrack', 'previoustrack']) {
            document.addEventListener('aer-' + action + '-on', () => sessionActions.add(action));
            document.addEventListener('aer-' + action + '-off', () => sessionActions.delete(action));
        }
        let vkRow;
        function yandexAd(player) {
            if (!yandex || (player.range && !player.range.disabled)) return false;
            // During an audio insert Yandex keeps the last MediaSession title
            // but removes the track and timeline and disables both skip buttons.
            return (!player.title && player.previous && player.next &&
                    !usable(player.previous) && !usable(player.next)) ||
                !!document.querySelector('[aria-label="Закрыть рекламу"], [title="Закрыть рекламу"], [aria-label="Close ad"], [title="Close ad"]') ||
                Array.from(document.querySelectorAll('button, [role=button]')).some(el =>
                    /^(Закрыть рекламу|Close ad)$/i.test(label(el)));
        }
        function servicePlayer() {
            const q = selector => document.querySelector(selector);
            if (youtube) {
                const bar = q('ytmusic-player-bar');
                const params = new URLSearchParams(location.search);
                const id = params.get('v');
                // YouTube's back button may restart the current video instead.
                const selected = params.has('list') ? q('ytd-playlist-panel-video-renderer[selected]') : null;
                const previousVideo = selected?.previousElementSibling?.matches('ytd-playlist-panel-video-renderer')
                    ? selected.previousElementSibling.querySelector('a[href*="/watch?"]') : null;
                const prior = previousVideo && new URL(previousVideo.href);
                const sameQueue = prior && prior.origin === location.origin && prior.pathname === '/watch' &&
                    prior.searchParams.get('list') === params.get('list') && prior.searchParams.has('v');
                return bar ? {
                    title: text(bar.querySelector('.title')),
                    artist: text(bar.querySelector('.byline a')),
                    previous: bar.querySelector('.previous-button'),
                    next: bar.querySelector('.next-button'),
                    image: bar.querySelector('img')
                } : {
                    title: text(q('h1.ytd-watch-metadata, ytd-watch-metadata h1, #above-the-fold #title h1')),
                    artist: text(q('#owner #channel-name, #upload-info #channel-name, #owner a[href^="/@"]')),
                    previous: sameQueue ? previousVideo : q('#movie_player .ytp-prev-button:not([style*="display: none"])'),
                    next: q('#movie_player .ytp-next-button:not([style*="display: none"])'),
                    thumbnail: id && /^[\w-]{11}$/.test(id) ? 'https://i.ytimg.com/vi/' + id + '/hqdefault.jpg' : null
                };
            }
            if (spotify) {
                return {
                    button: q('button[data-testid="control-button-playpause"]'),
                    previous: q('button[data-testid="control-button-skip-back"]'),
                    next: q('button[data-testid="control-button-skip-forward"]'),
                    title: text(q('[data-testid="context-item-link"], [data-testid="now-playing-widget"] a[href^="/track/"]')),
                    artist: text(q('[data-testid="context-item-info-artist"], [data-testid="now-playing-widget"] a[href^="/artist/"]')),
                    image: q('[data-testid="now-playing-widget"] img, [data-testid="cover-art-image"] img'),
                    range: q('[data-testid="playback-progressbar"] input[type=range], input[aria-label*="позиции трека"], input[aria-label="Change progress"]'),
                    duration: time(text(q('[data-testid="playback-duration"]'))),
                    position: time(text(q('[data-testid="playback-position"]')))
                };
            }
            if (soundcloud) {
                const bar = q('.playControls');
                if (!bar) return {};
                const button = bar.querySelector('.playControl');
                return {button, playing: button?.classList.contains('playing'),
                    next: bar.querySelector('.skipControl__next'), previous: bar.querySelector('.skipControl__previous'),
                    title: bar.querySelector('.playbackSoundBadge__titleLink')?.title,
                    artist: text(bar.querySelector('.playbackSoundBadge__lightLink')),
                    image: bar.querySelector('.playbackSoundBadge__avatar .sc-artwork')};
            }
            if (!vk && !yandex) return {};
            const labelledBar = q('[aria-label="Плеер"], [aria-label="Player"]');
            let bar = vk ? labelledBar || q('.top_audio_player, .audio_page_player, .audioPlayer, [class*="AudioPlayer__root"], [class*="MusicPlayer_root"]')
                : labelledBar || q('[class*="PlayerBarDesktop_root"], [class*="PlayerBarMobile_root"], [data-test-id="PLAYERBAR_DESKTOP"], .player-controls') ||
                  q('[aria-label="Управление таймкодом"]')?.closest('footer, section, [class*="PlayerBar"]');
            if (yandex) {
                // Accessible player names may come from a heading via aria-labelledby.
                let root = q('input[aria-label*="таймкод"], input[aria-label*="timecode" i]');
                while (root && root !== document.body) {
                    if (root.querySelector('a[href*="/track/"]') && root.querySelector('button')) {
                        bar = root;
                        break;
                    }
                    root = root.parentElement;
                }
            }
            if (vk) {
                const active = Array.from(document.querySelectorAll('[aria-label^="Поставить"], [aria-label^="Pause"]'))
                    .find(el => playbackState(el) && el.closest('button, [role=button]'));
                if (active) vkRow = active.closest('button, [role=button]');
                if (vkRow?.isConnected && !bar?.querySelector('.top_audio_player_play, .audio_page_player_play')) {
                    let row = vkRow.parentElement;
                    while (row && row !== document.body && !row.querySelector('a[href*="/audio"]:not([href*="/audios"])')) row = row.parentElement;
                    if (row && row !== document.body) return {
                        button: vkRow, title: text(row.querySelector('a[href*="/audio"]')),
                        artist: text(row.querySelector('a[href*="/artist/"]')), image: row.querySelector('img')
                    };
                }
            }
            if (!bar) return {};
            const buttons = Array.from(bar.querySelectorAll('button, [role=button]'));
            const byName = re => buttons.find(b => re.test(label(b)));
            const button = bar.querySelector('.top_audio_player_play, .audio_page_player_play, [data-test-id="PLAY_BUTTON"]') ||
                buttons.find(b => playbackState(b) !== undefined);
            const range = bar.querySelector('input[aria-label*="таймкод"], input[aria-label*="позиции"], input[aria-label*="перемот" i], input[type=range]:not([aria-label*="ромкост"]):not([aria-label*="olume"])');
            return {
                button, range,
                playing: playbackState(button) ?? (vk && button ? !!button.closest('.playing, .audio_playing, .top_audio_player_playing') : undefined),
                previous: bar.querySelector('.top_audio_player_prev, .audio_page_player_prev') || byName(/^(предыдущ|назад|prev)/i),
                next: bar.querySelector('.top_audio_player_next, .audio_page_player_next') || byName(/^(следующ|далее|next)/i),
                title: text(bar.querySelector('.top_audio_player_title, .audio_page_player_title, a[href*="/track/"], [class*="Meta_title"], .track__title')),
                artist: text(bar.querySelector('.top_audio_player_artist, .audio_page_player_artist, a[href*="/artist/"], .d-artists')),
                image: bar.querySelector('.top_audio_player_cover, .audio_page_player_cover, img[src*="music-content"], img')
            };
        }
        function imageURL(image) {
            if (!image) return;
            return image.currentSrc || image.src || image.querySelector('img')?.currentSrc || image.style.backgroundImage.match(/url\(["']?([^"')]+)/)?.[1];
        }
        function timeline(p) {
            const range = p.range;
            const max = Number(range?.max);
            const duration = p.duration || (max > 1 ? max : 0);
            const position = max > 0 ? Number(range.value) * duration / max : p.position || 0;
            return {duration, position, canSeek: !!range && !range.disabled && duration > 0 && max > 0};
        }
        function seek(player, seconds) {
            const {canSeek, duration} = timeline(player);
            if (!canSeek) return;
            const input = player.range;
            const value = Math.min(1, Math.max(0, seconds / duration)) * Number(input.max);
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, String(value));
            for (const name of ['input', 'change']) input.dispatchEvent(new Event(name, {bubbles:true}));
        }
        // WebKit can resume a detached media element when its tab is mounted
        // again. Honour a background pause through that one visibility change.
        let backgroundPause, resumeDeadline = 0;
        function releasePause() {
            backgroundPause = null;
            resumeDeadline = 0;
        }
        for (const name of ['pointerdown', 'keydown'])
            document.addEventListener(name, e => { if (e.isTrusted) releasePause() }, true);
        document.addEventListener('visibilitychange', () => {
            if (!document.hidden && backgroundPause) resumeDeadline = performance.now() + 650;
        });
        document.addEventListener('play', e => {
            if (e.target !== backgroundPause) return;
            if (!resumeDeadline || performance.now() < resumeDeadline) e.target.pause();
            releasePause();
        }, true);
        const send = value => webkit.messageHandlers.aerMusic.postMessage(value);
        // VK empties the old Audio before starting the next one. Keep the
        // island attached to this tab briefly instead of showing a paused tab.
        let skipDeadline = 0, pendingClear;
        function clear() {
            if (current || remoteKey) {
                const remaining = skipDeadline - performance.now();
                if (remaining > 0) {
                    pendingClear = setTimeout(() => {
                        pendingClear = null;
                        send({});
                    }, remaining);
                } else send({});
            }
            releasePause();
            current = artworkKey = remoteKey = null;
        }
        function update(event) {
            const el = event.target;
            if (!(el instanceof HTMLMediaElement)) return;
            const playing = !el.paused && !el.ended;
            if (el !== current && (!playing || el.readyState < 2)) return;
            if (event.type === 'timeupdate' && performance.now() - lastTime < 900) return;
            const metadata = navigator.mediaSession?.metadata;
            const musicVideo = youtube || !!metadata?.artist || host.startsWith('music.');
            const player = yandex ? servicePlayer() : null;
            if (yandexAd(player) || (youtube && el.closest('.ad-showing, ytd-video-preview, ytd-moving-thumbnail-renderer'))) {
                if (current === el) clear();
                return;
            }
            if (el.ended || el.error || el.muted || !el.volume || event.type === 'emptied' ||
                (el.duration > 0 && el.duration < 5) || (!musicVideo && el instanceof HTMLVideoElement)) {
                if (current === el) clear();
                return;
            }
            if (el !== current && current && !current.paused && event.type === 'timeupdate') return;
            remoteKey = null;
            current = el;
            lastTime = performance.now();
            publish(metadata, player || servicePlayer(), playing, el);
        }
        function publish(metadata, player, playing, el) {
            const data = {
                title: (metadata?.title || player.title || el?.title || document.title || host).trim().slice(0, 200),
                artist: (metadata?.artist || player.artist || host).trim().slice(0, 120),
                ...(el ? {position: el.currentTime || 0, duration: Number.isFinite(el.duration) ? el.duration : 0,
                           canSeek: Number.isFinite(el.duration) && el.duration > 0} : timeline(player)),
                previous: sessionActions.has('previoustrack') || usable(player.previous),
                next: sessionActions.has('nexttrack') || usable(player.next),
                playing
            };
            const art = metadata?.artwork?.slice(0, 8) || [];
            // A VK row may contain several unrelated images. Use the track's
            // own artwork when available, including after a background skip.
            if (vk && art.some(item => item.src?.startsWith('https://'))) player.image = null;
            // The compact player can have a placeholder while the visible list
            // already has the cover. Only use an exact track label as fallback.
            if (yandex && !player.image?.naturalWidth) {
                player.image = Array.from(document.images).slice(0, 160).find(img =>
                    img.alt === 'Трек ' + data.title || img.alt === 'Track ' + data.title) || player.image;
            }
            data.images = [...new Set([player.thumbnail, ...art.map(item => item.src), imageURL(player.image)]
                .filter(url => url?.startsWith('https://') && url.length <= 2048))];
            const key = [data.title, data.artist, art[0]?.src, imageURL(player.image)].join('|');
            if (artworkKey !== key) {
                artworkKey = key;
                sentCover = !art.length && !player.image;
                data.cover = '';
            }
            if (!sentCover) {
                const images = document.images;
                for (let i = -1; i < Math.min(160, images.length); i++) {
                    const image = i < 0 ? player.image : images[i];
                    if (!image?.naturalWidth || (i >= 0 && !art.some(item => item.src === image.currentSrc))) continue;
                    sentCover = true;
                    try {
                        const canvas = document.createElement('canvas');
                        canvas.width = canvas.height = 128;
                        canvas.getContext('2d').drawImage(image, 0, 0, 128, 128);
                        data.cover = canvas.toDataURL('image/jpeg', 0.86).split(',')[1];
                    } catch {}
                    break;
                }
            }
            if (pendingClear) {
                clearTimeout(pendingClear);
                pendingClear = null;
                skipDeadline = 0;
            }
            send(data);
        }
        const events = ['playing','pause','timeupdate','seeked','ended','volumechange','emptied','error'];
        const detached = new WeakSet();
        if (vk || yandex || spotify) document.addEventListener('aer-detached-audio', e => {
            const audio = e.relatedTarget;
            if (!(audio instanceof HTMLAudioElement) || audio.ownerDocument !== document || detached.has(audio)) return;
            detached.add(audio);
            for (const name of events) audio.addEventListener(name, event => {
                if (!audio.isConnected) update(event);
            });
        });
        for (const name of events)
            document.addEventListener(name, update, true);
        // Detached Audio/Web Audio has no document media events. Observe only
        // known player sites and use their own labelled transport button.
        function transport() {
            const player = servicePlayer();
            if (yandexAd(player)) return;
            const button = player.button;
            if (!usable(button)) return;
            player.playing ??= playbackState(button);
            if (player.playing === undefined) return;
            return player;
        }
        function refreshPlayer() {
            if (current && !current.isConnected && !detached.has(current)) clear();
            if (current) return;
            const player = transport();
            const metadata = navigator.mediaSession?.metadata;
            if (!player || !(player.title || metadata?.title)) {
                if (remoteKey) clear();
                return;
            }
            if (!player.playing && !remoteKey) return;
            const next = [player.playing, player.title, player.artist, imageURL(player.image),
                          usable(player.previous), usable(player.next), player.range?.value, player.position, player.duration,
                          metadata?.title, metadata?.artist, metadata?.artwork?.[0]?.src].join('|');
            if (remoteKey === next && (sentCover || !player.image?.naturalWidth)) return;
            remoteKey = next;
            publish(metadata, player, player.playing);
        }
        if (spotify || yandex || vk || soundcloud) {
            let scheduled, clock;
            const observer = new MutationObserver(() => {
                if (scheduled || (current && (current.isConnected || detached.has(current)))) return;
                scheduled = setTimeout(() => { scheduled = null; refreshPlayer(); }, 500);
            });
            function start() {
                if (clock) return;
                observer.observe(document, {subtree:true, childList:true, attributes:true, attributeFilter:[...(vk || soundcloud ? ['class'] : []), 'aria-label','aria-disabled','disabled','title','src']});
                refreshPlayer();
                clock = setInterval(() => { if (remoteKey) refreshPlayer(); }, 1000);
            }
            addEventListener('DOMContentLoaded', start, {once:true});
            addEventListener('pageshow', start);
            addEventListener('pagehide', () => {
                clearInterval(clock);
                observer.disconnect();
                clearTimeout(scheduled);
                clock = scheduled = null;
            });
        }
        addEventListener('pagehide', () => {
            skipDeadline = 0;
            if (pendingClear) {
                clearTimeout(pendingClear);
                pendingClear = null;
                send({});
            }
            clear();
        });
        globalThis.aerMusicControl = seconds => {
            if (seconds === 'previous' || seconds === 'next') {
                if (sessionActions.has(seconds + 'track')) {
                    skipDeadline = performance.now() + 2000;
                    document.dispatchEvent(new Event('aer-command-' + seconds + 'track'));
                    return;
                }
                const button = servicePlayer()[seconds];
                if (usable(button)) button.click();
                return;
            }
            if (!current) {
                const player = remoteKey && transport();
                if (player) {
                    if (typeof seconds === 'number') seek(player, seconds);
                    else player.button.click();
                    refreshPlayer();
                }
                return;
            }
            if (typeof seconds === 'number') current.currentTime = seconds;
            else if (current.paused) {
                releasePause();
                current.play().catch(() => {});
            } else {
                if (document.hidden) {
                    backgroundPause = current;
                    resumeDeadline = 0;
                }
                current.pause();
            }
        };
    })();
    """#
}
#endif
