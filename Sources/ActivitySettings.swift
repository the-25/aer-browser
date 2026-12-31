import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Rebuild from the history snapshot. Clearing history also clears this summary.
struct ActivitySummary {
    struct Day: Identifiable {
        let id: Date
        var hours = Array(repeating: 0, count: 24)
        var count: Int { hours.reduce(0, +) }
    }
    let days: [Day]
    let sites: Int
    let hours: [Int]
    var visits: Int { days.reduce(0) { $0 + $1.count } }
    var activeDays: Int { days.filter { $0.count > 0 }.count }

    func highlightedDay(_ selection: Date?) -> Day? {
        if let selection, let day = days.first(where: { $0.id == selection }) { return day }
        return visits == 0 ? nil : days.last
    }

    init(history: [Visit], span: Int, now: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: now)
        var hosts = Set<String>()
        var counts: [Date: Day] = [:]
        var byHour = Array(repeating: 0, count: 24)
        let dates = (0..<span).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        let start = dates.first ?? today
        for visit in history where visit.visitedAt >= start.timeIntervalSince1970 && visit.visitedAt <= now.timeIntervalSince1970 {
            let date = Date(timeIntervalSince1970: visit.visitedAt)
            let startOfDay = calendar.startOfDay(for: date)
            let hour = calendar.component(.hour, from: date)
            counts[startOfDay, default: Day(id: startOfDay)].hours[hour] += 1
            byHour[hour] += 1
            if let host = URL(string: visit.url)?.host?.lowercased() { hosts.insert(host) }
        }
        days = dates.map { counts[$0] ?? Day(id: $0) }
        hours = byHour
        sites = hosts.count
    }
}

@MainActor struct ActivitySettings: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var span = 7
    @State private var selectedDay: Date?
    @State private var created: Date?
    @State private var saveFailed = false
    @AppStorage(AppBrand.key) private var appIcon = AppBrand().name
    @AppStorage(AppBrand.wallpaperKey) private var artwork = ""

    private var postcard: FlightPostcard {
        FlightPostcard(brand: AppBrand.wallpaper(artwork, icon: appIcon), created: created, locale: locale)
    }

    @State private var hoveringDay: Date?
    @State private var hoveringHour: Int?
    @State private var showingCard = false
    @StateObject private var certificateAnchor = CertificateAnchor()
    @Environment(\.colorScheme) private var scheme

    private var motion: Animation? {
        reduceMotion || !model.preferences.appearance.interfaceAnimations ? nil : .easeInOut(duration: 0.22)
    }

    private var tint: Color {
        let dark = scheme == .dark
        switch postcard.brand.palette {
        case .silver: return Color(hex: dark ? 0x8ACDFB : 0x336ABD)
        case .polar: return Color(hex: dark ? 0x5DE0D6 : 0x007D82)
        case .pearl: return Color(hex: dark ? 0xBAADFF : 0x7356C4)
        case .sunset: return Color(hex: dark ? 0xFFA78E : 0xC64B43)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                Text(AerL10n.string("Activity")).font(.system(size: 23, weight: .semibold))
                SettingsInfoButton(detail: AerL10n.string("Based on up to 500 recent visits in local history. Private browsing is excluded."))
                Spacer()
                Picker(AerL10n.string("Date range"), selection: $span) {
                    Text(AerL10n.string("7 days")).tag(7)
                    Text(AerL10n.string("30 days")).tag(30)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 172)
                .onChange(of: span) { _, _ in selectedDay = nil; hoveringDay = nil }
            }
            TimelineView(.everyMinute) { clock in
                let summary = ActivitySummary(history: model.history, span: span, now: clock.date, calendar: .current)
                VStack(spacing: 20) {
                    HStack(spacing: 10) {
                        metric("Visits", summary.visits)
                        metric("Websites", summary.sites)
                        metric("Active days", summary.activeDays)
                    }
                    chart(summary)
                    Divider()
                    hours(summary)
                }
                .padding(20)
                .background(palette.floating, in: RoundedRectangle(cornerRadius: 20))
                .animation(motion, value: span)
                .animation(motion, value: selectedDay)
            }
            certificateRow
        }
        .onAppear { created = model.profileCreatedAt }
        .alert(AerL10n.string("Could not save the certificate."), isPresented: $saveFailed) {
            Button(AerL10n.string("OK")) {}
        }
    }

    private var certificateRow: some View {
        HStack(spacing: 12) {
            postcard.thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(AerL10n.string("First flight")).font(.system(size: 14, weight: .semibold))
                if let created {
                    Text(AerL10n.format("Profile created in %@", created.formatted(.dateTime.month(.wide).year().locale(locale))))
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Button { showingCard = true } label: {
                Label(AerL10n.string("View certificate"), systemImage: "ticket")
            }
            .fixedSize()
            .accessibilityIdentifier("aer-activity-view-certificate")
            .background(CertificateAnchorView(anchor: certificateAnchor).allowsHitTesting(false))
            .popover(isPresented: $showingCard) {
                VStack(spacing: 14) {
                    postcard
                    HStack {
                        SettingsInfoButton(detail: AerL10n.string("This certificate contains no browsing data."))
                        Spacer()
                        Button { savePostcard() } label: {
                            Label(AerL10n.string("Save certificate…"), systemImage: "square.and.arrow.down")
                        }
                        .accessibilityIdentifier("aer-activity-save-certificate")
                    }
                }
                .padding(16).frame(width: 460)
            }
        }
        .padding(.horizontal, 6)
    }

    private func metric(_ label: String, _ number: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(number, format: .number)
                .font(.system(size: 32, weight: .medium, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText(value: Double(number)))
            Text(AerL10n.string(label)).font(.system(size: 13, weight: .medium)).foregroundStyle(palette.subtle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).locale(locale))
    }

    private func chart(_ summary: ActivitySummary) -> some View {
        let current = summary.highlightedDay(hoveringDay ?? selectedDay)
        let peak = max(1, summary.days.map(\.count).max() ?? 0)
        return VStack(spacing: 10) {
            HStack {
                Text(AerL10n.string("By day")).font(.headline)
                Spacer()
                Text(current.map { AerL10n.format("%@ · %d visits", label($0.id), $0.count) }
                     ?? AerL10n.string("No visits in this period"))
                    .foregroundStyle(tint).monospacedDigit()
            }
            GeometryReader { proxy in
                let width = proxy.size.width / CGFloat(summary.days.count)
                let height = proxy.size.height
                let points = summary.days.enumerated().map { index, day in
                    CGPoint(x: (CGFloat(index) + 0.5) * width, y: height * (1 - CGFloat(day.count) / CGFloat(peak)))
                }
                ZStack(alignment: .topLeading) {
                    Path { path in
                        for y in [CGFloat.zero, height / 2, height] {
                            path.move(to: CGPoint(x: 0, y: y))
                            path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                        }
                    }.stroke(palette.rule, style: StrokeStyle(lineWidth: 0.7, dash: [3, 4]))
                    ActivityCurve(points: points, closed: true)
                        .fill(LinearGradient(colors: [tint.opacity(0.26), tint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    ActivityCurve(points: points, closed: false)
                        .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    ForEach(Array(summary.days.enumerated()), id: \.element.id) { i, day in
                        let active = current?.id == day.id
                        if active || span == 7 {
                            Circle().fill(active ? tint : palette.floating)
                                .overlay(Circle().stroke(tint, lineWidth: 1.5))
                                .frame(width: active ? 9 : 5, height: active ? 9 : 5)
                                .shadow(color: tint.opacity(active ? 0.5 : 0), radius: 5)
                                .position(points[i])
                        }
                        Button { selectedDay = selectedDay == day.id ? nil : day.id } label: {
                            Color.clear.frame(width: width, height: height + 16).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: points[i].x, y: height / 2)
                        .onHover { inside in
                            if inside { hoveringDay = day.id } else if hoveringDay == day.id { hoveringDay = nil }
                        }
                        .accessibilityLabel(label(day.id)).accessibilityValue(String(day.count))
                        .accessibilityAddTraits(selectedDay == day.id ? .isSelected : [])
                    }
                }
            }.frame(height: 110).padding(.vertical, 6)
            HStack {
                ForEach(summary.days.count == 7 ? [0, 1, 2, 3, 4, 5, 6] : [0, 7, 14, 21, 29], id: \.self) { i in
                    if span != 7 && i > 0 { Spacer() }
                    Text(label(summary.days[i].id))
                        .frame(maxWidth: span == 7 ? .infinity : nil)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }.font(.system(size: 11)).foregroundStyle(palette.subtle)
        }
    }

    private func hours(_ summary: ActivitySummary) -> some View {
        let day = summary.days.first { $0.id == selectedDay }
        let counts = day?.hours ?? summary.hours
        let peak = max(1, counts.max() ?? 0)
        return VStack(spacing: 10) {
            HStack {
                Text(AerL10n.string("By hour")).font(.headline)
                if let day {
                    Button { selectedDay = nil } label: {
                        HStack(spacing: 4) { Text(label(day.id)); Image(systemName: "xmark.circle.fill") }
                    }.buttonStyle(.plain).foregroundStyle(tint)
                }
                Spacer()
                if let h = hoveringHour ?? counts.firstIndex(of: peak) {
                    Text(AerL10n.format("%@ · %d visits", String(format: "%02d:00", h), counts[h]))
                        .foregroundStyle(tint).monospacedDigit()
                }
            }
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<24, id: \.self) { h in
                    let value = counts[h]
                    let intensity = Double(value) / Double(peak)
                    Capsule().fill(value == 0 ? palette.rule : tint.opacity(hoveringHour == h ? 1 : 0.3 + 0.7 * intensity))
                        .frame(height: max(4, 64 * intensity))
                        .frame(maxWidth: .infinity, minHeight: 64, alignment: .bottom)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            if inside { hoveringHour = h } else if hoveringHour == h { hoveringHour = nil }
                        }
                        .accessibilityElement().accessibilityLabel(String(format: "%02d:00", h))
                        .accessibilityValue(String(value))
                }
            }
            HStack {
                ForEach([0, 6, 12, 18, 23], id: \.self) { h in
                    if h > 0 { Spacer() }
                    Text(String(format: "%02d:00", h))
                }
            }.font(.system(size: 11)).foregroundStyle(palette.subtle)
        }
    }

    private func savePostcard() {
        // The popover may be key. Attach the sheet to the actual settings tab or window.
        showingCard = false
        guard let window = certificateAnchor.view?.window else { saveFailed = true; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "aer-first-flight.png"
        let card = postcard
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                guard let data = card.png() else { saveFailed = true; return }
                try data.write(to: url, options: .atomic)
            } catch { saveFailed = true }
        }
    }
}

@MainActor private final class CertificateAnchor: ObservableObject {
    weak var view: NSView?
}

private struct CertificateAnchorView: NSViewRepresentable {
    let anchor: CertificateAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

private struct ActivityCurve: Shape {
    let points: [CGPoint]
    let closed: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for (a, b) in zip(points, points.dropFirst()) {
            let mid = (a.x + b.x) / 2
            path.addCurve(to: b, control1: CGPoint(x: mid, y: a.y), control2: CGPoint(x: mid, y: b.y))
        }
        if closed {
            path.addLine(to: CGPoint(x: last.x, y: rect.maxY))
            path.addLine(to: CGPoint(x: first.x, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

@MainActor struct FlightPostcard: View {
    let brand: AppBrand
    let created: Date?
    let locale: Locale

    // The pearl finish follows the original aer icon, independently of the wallpaper.
    private var pearl: LinearGradient {
        LinearGradient(colors: [0xFFD2E9, 0xFFF2DA, 0xBCF6EB, 0xAFCAFF, 0x797BEC].map { Color(hex: $0) },
                       startPoint: UnitPoint(x: 0.64, y: 0.08), endPoint: UnitPoint(x: 0.24, y: 1))
    }

    private var seal: some View {
        pearl.mask(BirdSilhouette(bird: brand.bird))
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
    }

    var thumbnail: some View {
        seal.frame(width: 34, height: 34)
            .frame(width: 54, height: 36)
            .background(.black, in: RoundedRectangle(cornerRadius: 7))
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("aer.").font(.system(size: 28, weight: .medium)).tracking(-1.5)
                Spacer()
                Text(AerL10n.string("First flight"))
                    .font(.system(size: 29, weight: .medium)).tracking(-0.9)
                if let created {
                    Text(AerL10n.format("Profile created in %@", created.formatted(.dateTime.month(.wide).year().locale(locale))))
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(Color(hex: 0xF1F1FB))
            .padding(.vertical, 20).padding(.leading, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            seal.frame(width: 150, height: 150).padding(.trailing, 10)
        }
        .frame(height: 164)
        .background(.black, in: RoundedRectangle(cornerRadius: 16))
    }

    func png() -> Data? {
        let renderer = ImageRenderer(content: self.frame(width: 600))
        renderer.scale = 3
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

@MainActor struct AboutAerSettings: View {
    @Environment(\.colorScheme) private var scheme
    let palette: AerPalette
    let checkForUpdates: (() -> Void)?
    let animationsEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tilt = CGSize.zero
    @AppStorage(AppBrand.key) private var icon = AppBrand().name
    @State private var copied = false
    @State private var notices: String?

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return AerL10n.format("Version %@ · Build %@", release, build)
    }

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                if let image = AppBrand.resolve(icon).image {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 88, height: 88)
                         .shadow(color: .black.opacity(0.14), radius: 12, x: -tilt.width * 4, y: 7 - tilt.height * 4)
                        .rotation3DEffect(.degrees(tilt.width * 12), axis: (0, 1, 0))
                        .rotation3DEffect(.degrees(-tilt.height * 12), axis: (1, 0, 0))
                        .animation(.spring(duration: 0.25, bounce: 0.18), value: tilt)
                        .onContinuousHover { phase in
                            if case .active(let p) = phase, animationsEnabled, !reduceMotion {
                                tilt = CGSize(width: p.x / 44 - 1, height: p.y / 44 - 1)
                            } else { tilt = .zero }
                        }
                }
                Text("aer.").font(.system(size: 54, weight: .medium)).tracking(-3)
                Text(version).font(.system(size: 13)).foregroundStyle(palette.subtle)
                #if AER_BUILD_PREVIEW
                Text(AerL10n.string("Build Preview")).font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.subtle)
                #endif
            }
            .frame(maxWidth: .infinity).padding(.vertical, 36)
            .background {
                HomeBackgroundView(background: .opal, palette: palette, dark: scheme == .dark,
                                   fixedBirdOnRight: true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22))
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString("aer. " + version, forType: .string)
                } label: {
                    Label(AerL10n.string(copied ? "Copied" : "Copy version"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .task(id: copied) {
                    if copied { try? await Task.sleep(for: .seconds(2)); copied = false }
                }
                Spacer()
                if let checkForUpdates {
                    Button(AerL10n.string("Check for Updates…"), action: checkForUpdates)
                }
            }
            if let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt") {
                DisclosureGroup(AerL10n.string("Third-party notices")) {
                    Text(verbatim: notices ?? "").font(.system(size: 11)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
                        .onAppear { notices = try? String(contentsOf: url, encoding: .utf8) }
                }
                .padding(16).background(palette.floating, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }
}
