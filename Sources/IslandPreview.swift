#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import SwiftUI

/// No web view, audio session or references to the window's actual player.
@MainActor final class IslandDemoPlayer: IslandPlayer {
    private static let songs = [
        ("Afterglow", "June Vale", 204.0, cover(0x432C86, 0xFF956E)),
        ("Blue Hour", "North Shore", 176.0, cover(0x082F67, 0x4EDBCB)),
        ("Dunes", "Sol", 232.0, cover(0x993A39, 0xFFD585))
    ]

    private static func cover(_ sky: UInt32, _ horizon: UInt32) -> NSImage {
        let top = NSColor(Color(hex: sky))
        let bottom = NSColor(Color(hex: horizon))
        return NSImage(size: NSSize(width: 96, height: 96), flipped: false) { rect in
            NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: -90)
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: CGRect(x: 33, y: 33, width: 30, height: 30)).fill()
            for i in 0..<3 {
                top.withAlphaComponent(0.42).setFill()
                let x = i == 1 ? 12 : -65
                NSBezierPath(ovalIn: CGRect(x: x, y: -44 - 9 * i, width: 160, height: 85)).fill()
            }
            return true
        }
    }

    // Independent silent examples keep the selected song and position per player.
    private struct Session {
        var index: Int
        var playing: Bool
        var position: Double
    }
    @Published private var sessions = [Session(index: 0, playing: true, position: 42),
                            Session(index: 1, playing: false, position: 18),
                            Session(index: 2, playing: false, position: 65)]
    var sourceCount: Int { sessions.count }
    @Published private(set) var sourceIndex = 0
    func sourceTitle(_ index: Int) -> String? {
        guard sessions.indices.contains(index) else { return nil }
        let song = Self.songs[sessions[index].index]
        return song.0 + " · " + song.1
    }

    func selectSource(_ index: Int) {
        guard sessions.indices.contains(index) else { return }
        sourceIndex = index
    }

    var track: MusicTrack? {
        let session = sessions[sourceIndex]
        let song = Self.songs[session.index]
        return MusicTrack(title: song.0, artist: song.1, playing: session.playing, duration: song.2,
                          position: session.position, artwork: song.3, canPrevious: true, canNext: true, canSeek: true)
    }

    func toggle() { sessions[sourceIndex].playing.toggle() }
    func next() { skip(1, in: sourceIndex) }
    func previous() { skip(-1, in: sourceIndex) }

    private func skip(_ step: Int, in source: Int) {
        let count = Self.songs.count
        sessions[source].index = (sessions[source].index + count + step) % count
        sessions[source].position = 0
    }

    func seek(to seconds: Double) {
        sessions[sourceIndex].position = min(max(0, seconds), Self.songs[sessions[sourceIndex].index].2)
    }

    func tick() {
        for i in sessions.indices where sessions[i].playing {
            if sessions[i].position + 1 >= Self.songs[sessions[i].index].2 { skip(1, in: i) }
            else { sessions[i].position += 1 }
        }
    }
}

struct IslandPreview: View {
    let palette: AerPalette
    let animated: Bool
    @StateObject private var demo = IslandDemoPlayer()
    private var preferences = IslandPreferences()

    private var hint: String {
        if !preferences.enabled { return "aer Island is off." }
        if !preferences.music { return "Music controls are off." }
        return preferences.hover ? "Hover over the cover or click it to try the player without sound."
                                 : "Click the cover to try the player without sound."
    }

    var body: some View {
        GeometryReader { proxy in
            let shell = RoundedRectangle(cornerRadius: 18, style: .continuous)
            let width = min(218, max(0, proxy.size.width - 86))
            ZStack(alignment: .top) {
                Text(AerL10n.string(hint))
                    .font(.system(size: 12)).foregroundStyle(palette.subtle)
                    .multilineTextAlignment(.center).frame(maxWidth: 285)
                    .padding(.top, 76)
                MusicSurface(playback: demo, glass: shell.fill(palette.floating)
                    .overlay(shell.strokeBorder(palette.rule))
                    .shadow(color: palette.shadow, radius: 6, y: 2),
                    width: width, height: 36, room: proxy.size.width,
                    enabled: true, animated: animated, palette: palette)
                    .overlay {
                        Text(verbatim: "aer.app").font(.system(size: 13, weight: .medium))
                            .allowsHitTesting(false)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 18)
        }
        .frame(height: 184)
        .background(palette.shade.opacity(0.6), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(palette.rule))
        .task(id: preferences.showsMusic) {
            guard preferences.showsMusic else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                demo.tick()
            }
        }
    }
}
#endif
