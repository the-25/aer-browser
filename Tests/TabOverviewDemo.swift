import AppKit
import SwiftUI

/// A window with six sample tabs and the real overview, for checking the
/// motion side by side with Safari: pinch on the trackpad, Shift-Command-\
/// to toggle, Escape to leave, Command-T for a new tab.
@main enum TabOverviewDemo {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = TabOverviewDemoDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor final class TabOverviewDemoDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let tabs = DemoTabs()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "aer — Tab Overview Demo"
        window.contentView = NSHostingView(rootView: DemoWindow(tabs: tabs))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.mainMenu = menu()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func menu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let viewItem = NSMenuItem()
        let view = NSMenu(title: "View")
        let toggle = NSMenuItem(title: "Show All Tabs", action: #selector(toggle), keyEquivalent: "\\")
        toggle.keyEquivalentModifierMask = [.command, .shift]
        toggle.target = self
        view.addItem(toggle)
        let new = NSMenuItem(title: "New Tab", action: #selector(newTab), keyEquivalent: "t")
        new.target = self
        view.addItem(new)
        viewItem.submenu = view
        main.addItem(viewItem)
        return main
    }

    @objc private func toggle() { tabs.toggleToken += 1 }
    @objc private func newTab() { tabs.newTab() }
}

/// The demo's tabs: generated pictures stand in for WebKit snapshots.
@MainActor final class DemoTabs: ObservableObject, TabOverviewHost {
    struct Tab { let id: String; var title: String; var picture: NSImage?; var icon: NSImage? }

    @Published var tabs: [Tab]
    @Published var activeID: String
    @Published var presented = false
    @Published var toggleToken = 0
    @Published var newTabToken = 0
    weak var pane: NSView?
    private var counter = 0

    init() {
        let size = CGSize(width: 1440, height: 812)
        tabs = [
            Tab(id: "table", title: "Квартальный отчёт — таблица продаж по регионам и каналам",
                picture: DemoPictures.table(size), icon: DemoPictures.icon(.systemGreen, "tablecells")),
            Tab(id: "dark", title: "Документация разработчика", picture: DemoPictures.darkDocs(size),
                icon: DemoPictures.icon(.systemIndigo, "chevron.left.forwardslash.chevron.right")),
            Tab(id: "photo", title: "Горы на рассвете — фотография", picture: DemoPictures.photo(size),
                icon: DemoPictures.icon(.systemOrange, "photo")),
            Tab(id: "news", title: "Новости", picture: DemoPictures.article(size),
                icon: DemoPictures.icon(.systemRed, "newspaper")),
            Tab(id: "night", title: "Музыка", picture: DemoPictures.player(size),
                icon: DemoPictures.icon(.systemPink, "music.note")),
            Tab(id: "start", title: "", picture: nil, icon: nil)
        ]
        activeID = "photo"
    }

    func picture(of id: String) -> NSImage? { tabs.first { $0.id == id }?.picture }

    func newTab() {
        if presented {
            addBlank()
            newTabToken += 1
        } else {
            addBlank()
        }
    }

    private func addBlank() {
        counter += 1
        let id = "blank-\(counter)"
        tabs.append(Tab(id: id, title: "", picture: nil, icon: nil))
        activeID = id
    }

    // MARK: TabOverviewHost

    var overviewCards: [TabCardData] {
        tabs.map { tab in
            TabCardData(id: tab.id, title: tab.title.isEmpty ? AerL10n.string("Start Page") : tab.title,
                        favicon: tab.icon, snapshot: tab.picture, isBlank: tab.picture == nil)
        }
    }

    var overviewActiveID: String { activeID }
    var overviewPresented: Bool { presented }
    var overviewAvailable: Bool { true }
    func overviewPresent() { presented = true }
    func overviewDismiss() { presented = false }
    func overviewOpen(_ id: String) { activeID = id }

    func overviewClose(_ id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if tabs.isEmpty { addBlank() }
        if activeID == id { activeID = tabs[min(index, tabs.count - 1)].id }
    }

    func overviewNewTab() { addBlank() }
    func overviewPaneView() -> NSView? { pane }
    func overviewLivePicture(_ completion: @escaping (NSImage?) -> Void) { completion(picture(of: activeID)) }
}

private struct DemoWindow: View {
    @ObservedObject var tabs: DemoTabs
    @StateObject private var motion = TabOverviewMotion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let toolbarHeight: CGFloat = 52

    var body: some View {
        ZStack(alignment: .top) {
            DemoPane(tabs: tabs)
                .padding(.top, toolbarHeight)
            TabOverviewLayer(host: tabs, motion: motion, reduceMotion: reduceMotion)
                .padding(.top, toolbarHeight)
            toolbar
        }
        .frame(minWidth: 900, minHeight: 600)
        .background(Color(white: 0.12))
        .ignoresSafeArea()
        .onChange(of: tabs.toggleToken) { _, _ in motion.toggle(host: tabs) }
        .onChange(of: tabs.newTabToken) { _, _ in motion.openAfterInsert(host: tabs) }
    }

    /// Stands in for aer's toolbar: glass, always visible.
    private var toolbar: some View {
        HStack(spacing: 8) {
            Spacer().frame(width: 72)
            DemoGlassButton(symbol: "sidebar.left")
            DemoGlassButton(symbol: "chevron.left")
            DemoGlassButton(symbol: "chevron.right")
            Spacer()
            Text(tabs.presented ? AerL10n.string("All tabs") : (tabs.overviewCards.first { $0.id == tabs.activeID }?.title ?? ""))
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .frame(width: 420, height: 32)
                .glassMaterial(Capsule(), interactive: true)
            Spacer()
            DemoGlassButton(symbol: "plus") { tabs.newTab() }
            DemoGlassButton(symbol: "square.on.square") { tabs.toggleToken += 1 }
        }
        .padding(.horizontal, 12)
        .frame(height: toolbarHeight)
        .background(Color(white: 0.16).opacity(0.92))
    }
}

private struct DemoGlassButton: View {
    let symbol: String
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassMaterial(Circle(), interactive: true)
    }
}

/// The active tab: a still picture in place of a page.
private struct DemoPane: NSViewRepresentable {
    @ObservedObject var tabs: DemoTabs

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0.165, alpha: 1).cgColor
        tabs.pane = view
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        view.image = tabs.picture(of: tabs.activeID)
        tabs.pane = view
    }
}

/// Pictures with the content that is hard to scale well: fine table lines,
/// dark pages, a large photograph and text.
@MainActor enum DemoPictures {
    static func icon(_ color: NSColor, _ symbol: String) -> NSImage {
        NSImage(size: CGSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let size = glyph.size
                glyph.draw(in: CGRect(x: (32 - size.width) / 2, y: (32 - size.height) / 2,
                                      width: size.width, height: size.height))
            }
            return true
        }
    }

    static func table(_ size: CGSize) -> NSImage {
        draw(size) { rect in
            NSColor.white.setFill(); rect.fill()
            NSColor(white: 0.96, alpha: 1).setFill()
            CGRect(x: 0, y: rect.height - 64, width: rect.width, height: 64).fill()
            text("Продажи по регионам", at: CGPoint(x: 40, y: rect.height - 44), size: 22, weight: .bold, color: .black)
            let rows = 24, columns = 8
            let top = rect.height - 110
            let rowHeight: CGFloat = 26
            let columnWidth = (rect.width - 80) / CGFloat(columns)
            for row in 0..<rows {
                let y = top - CGFloat(row) * rowHeight
                if row % 2 == 1 { NSColor(white: 0.975, alpha: 1).setFill(); CGRect(x: 40, y: y - rowHeight, width: rect.width - 80, height: rowHeight).fill() }
                NSColor(white: 0.86, alpha: 1).setFill()
                CGRect(x: 40, y: y - rowHeight, width: rect.width - 80, height: 1).fill()
                for column in 0..<columns {
                    let value = row == 0 ? ["Регион", "Янв", "Фев", "Мар", "Апр", "Май", "Июн", "Итого"][column]
                        : (column == 0 ? "Регион \(row)" : String(format: "%.1f", Double((row * 37 + column * 13) % 97) + 0.4))
                    text(value, at: CGPoint(x: 48 + CGFloat(column) * columnWidth, y: y - 19), size: 13,
                         weight: row == 0 ? .semibold : .regular, color: row == 0 ? .black : NSColor(white: 0.25, alpha: 1))
                }
            }
        }
    }

    static func darkDocs(_ size: CGSize) -> NSImage {
        draw(size) { rect in
            NSColor(red: 0.07, green: 0.08, blue: 0.1, alpha: 1).setFill(); rect.fill()
            NSColor(red: 0.1, green: 0.11, blue: 0.14, alpha: 1).setFill()
            CGRect(x: 0, y: 0, width: 280, height: rect.height).fill()
            for index in 0..<18 {
                text("Раздел \(index + 1)", at: CGPoint(x: 28, y: rect.height - 60 - CGFloat(index) * 30), size: 14,
                     weight: .regular, color: NSColor(white: index == 3 ? 0.95 : 0.55, alpha: 1))
            }
            text("TabOverviewStage", at: CGPoint(x: 330, y: rect.height - 80), size: 34, weight: .bold, color: .white)
            let code = ["let camera = TabOverviewCamera.pinned(", "    scale: pow(start, 1 - progress),",
                        "    world: session.world, screen: pointer)", "stage.apply(camera: camera, reveal: progress)"]
            NSColor(red: 0.13, green: 0.15, blue: 0.19, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: 330, y: rect.height - 330, width: rect.width - 400, height: 190),
                         xRadius: 12, yRadius: 12).fill()
            for (index, line) in code.enumerated() {
                text(line, at: CGPoint(x: 356, y: rect.height - 180 - CGFloat(index) * 34), size: 18, weight: .regular,
                     color: NSColor(red: 0.6, green: 0.85, blue: 1, alpha: 1), mono: true)
            }
        }
    }

    static func photo(_ size: CGSize) -> NSImage {
        draw(size) { rect in
            NSGradient(colors: [NSColor(red: 0.98, green: 0.62, blue: 0.4, alpha: 1),
                                NSColor(red: 0.42, green: 0.36, blue: 0.62, alpha: 1),
                                NSColor(red: 0.1, green: 0.13, blue: 0.3, alpha: 1)])?.draw(in: rect, angle: 90)
            NSColor(red: 1, green: 0.9, blue: 0.7, alpha: 0.9).setFill()
            NSBezierPath(ovalIn: CGRect(x: rect.width * 0.58, y: rect.height * 0.42, width: 120, height: 120)).fill()
            for (layer, shade) in [(0.0, 0.2), (1.0, 0.13), (2.0, 0.07)] {
                let path = NSBezierPath()
                path.move(to: .zero)
                var x: CGFloat = 0
                while x <= rect.width {
                    let y = rect.height * (0.42 - layer * 0.1) + sin(x / (120 + layer * 40) + layer) * 60 + cos(x / 47) * 14
                    path.line(to: CGPoint(x: x, y: y))
                    x += 12
                }
                path.line(to: CGPoint(x: rect.width, y: 0))
                path.close()
                NSColor(red: shade, green: shade * 0.9, blue: shade * 1.4, alpha: 1).setFill()
                path.fill()
            }
        }
    }

    static func article(_ size: CGSize) -> NSImage {
        draw(size) { rect in
            NSColor(white: 0.985, alpha: 1).setFill(); rect.fill()
            let column = CGRect(x: (rect.width - 720) / 2, y: 0, width: 720, height: rect.height)
            text("Новый обзор вкладок", at: CGPoint(x: column.minX, y: rect.height - 110), size: 44, weight: .bold, color: .black)
            NSColor(red: 0.55, green: 0.7, blue: 0.85, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: column.minX, y: rect.height - 420, width: 720, height: 270),
                         xRadius: 10, yRadius: 10).fill()
            for line in 0..<12 {
                let width = line % 4 == 3 ? 460 : 720
                NSColor(white: 0.78, alpha: 1).setFill()
                NSBezierPath(roundedRect: CGRect(x: column.minX, y: rect.height - 460 - CGFloat(line) * 26,
                                                 width: CGFloat(width), height: 10), xRadius: 5, yRadius: 5).fill()
            }
        }
    }

    static func player(_ size: CGSize) -> NSImage {
        draw(size) { rect in
            NSGradient(colors: [NSColor(red: 0.28, green: 0.05, blue: 0.2, alpha: 1), NSColor.black])?.draw(in: rect, angle: -60)
            NSColor(red: 0.95, green: 0.3, blue: 0.5, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: 80, y: rect.height - 420, width: 320, height: 320), xRadius: 16, yRadius: 16).fill()
            text("Плейлист дня", at: CGPoint(x: 440, y: rect.height - 160), size: 40, weight: .heavy, color: .white)
            for row in 0..<10 {
                text("\(row + 1)   Трек \(row + 1)", at: CGPoint(x: 80, y: rect.height - 480 - CGFloat(row) * 30),
                     size: 15, weight: .regular, color: NSColor(white: 0.8, alpha: 1))
            }
        }
    }

    private static func draw(_ size: CGSize, _ body: @escaping (CGRect) -> Void) -> NSImage {
        // Rasterized once, as WebKit's snapshots are.
        let image = NSImage(size: size, flipped: false) { rect in body(rect); return true }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let raster = NSImage(size: size)
        raster.addRepresentation(rep)
        return raster
    }

    private static func text(_ value: String, at point: CGPoint, size: CGFloat, weight: NSFont.Weight, color: NSColor,
                             mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        (value as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color])
    }
}
