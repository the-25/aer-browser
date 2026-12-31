import SwiftUI

@MainActor
struct HistoryPanel: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var periodHighlight
    @State private var filtersVisible = false
    @State private var period: Period = .all
    @State private var query = ""
    @State private var confirmingClear = false
    @FocusState private var searching: Bool

    enum Period: Int, CaseIterable {
        case all = 0, today = 1, week = 7, month = 30

        var title: String {
            switch self {
            case .all: return AerL10n.string("All")
            case .today: return AerL10n.string("Today")
            case .week: return AerL10n.string("7 days")
            case .month: return AerL10n.string("30 days")
            }
        }
    }

    static func sections(_ visits: [Visit], query: String, calendar: Calendar = .current,
                         period: Period = .all, now: Date = .now) -> [(day: Date, visits: [Visit])] {
        // Count local calendar days, even when a daylight-saving transition shifts midnight.
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: 1 - period.rawValue, to: today) ?? today
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? .distantFuture
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = visits.filter {
            if period != .all && !(first..<tomorrow).contains(Date(timeIntervalSince1970: $0.visitedAt)) { return false }
            return term.isEmpty || $0.title.localizedStandardContains(term) || $0.url.localizedStandardContains(term)
        }
        // Preserve the store's newest-first order, including its tie-breaker for equal timestamps.
        return Dictionary(grouping: matches) {
            calendar.startOfDay(for: Date(timeIntervalSince1970: $0.visitedAt))
        }.map { (day: $0.key, visits: $0.value) }.sorted { $0.day > $1.day }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(AerText.history).font(.system(size: 15, weight: .semibold))
                Spacer()
                if !model.isPrivate && !model.history.isEmpty { filterButton }
                Button { model.panel = nil } label: {
                    AerIcon(.close).frame(width: 14, height: 14).frame(width: 28, height: 28)
                }
                .keyboardShortcut(query.isEmpty && !confirmingClear ? .cancelAction : nil)
                .accessibilityLabel(AerText.close)
                .help(AerText.close)
            }
            .padding(.leading, 18).padding(.trailing, 10).padding(.vertical, 10)

            if model.isPrivate || model.history.isEmpty {
                empty(model.isPrivate ? AerText.privateHistory : AerText.noHistory)
            } else {
                HStack(spacing: 8) {
                    AerIcon(.search).frame(width: 14, height: 14).foregroundStyle(palette.subtle)
                        .accessibilityHidden(true)
                    TextField(AerText.search, text: $query)
                        .textFieldStyle(.plain)
                        .focused($searching)
                        .task {
                            // Transfer focus after the address editor has relinquished its session.
                            await Task.yield()
                            if !Task.isCancelled && model.panel == .history { searching = true }
                        }
                        .accessibilityLabel(AerText.search)
                }
                .padding(.horizontal, 11).frame(height: 31)
                .background(palette.ink.opacity(0.07), in: Capsule())
                .padding(.horizontal, 14).padding(.bottom, 4)

                if filtersVisible {
                    periodFilter
                        .padding(.horizontal, 14).padding(.vertical, 4)
                        .transition(.opacity.combined(with: .offset(y: -4)))
                }
                results
                if query.isEmpty && period == .all { clearControls.inspectTabsLayout("history-clear") }
            }
        }
        .foregroundStyle(palette.ink)
        .buttonStyle(AerControlButtonStyle(palette: palette, pressScale: 1))
        .tint(palette.controlAccent)
        .onChange(of: period) { confirmingClear = false }
        .onChange(of: query) { confirmingClear = false }
        .onExitCommand {
            if confirmingClear { confirmingClear = false }
            else if !query.isEmpty { query = "" }
            else { model.panel = nil }
        }
    }

    private var filterMotion: Animation? {
        AerControlMotion.panel(reduceMotion: reduceMotion || !model.preferences.appearance.interfaceAnimations)
    }

    private var periodFilter: some View {
        HStack(spacing: 3) {
            ForEach(Period.allCases, id: \.self) { option in
                let selected = period == option
                Button {
                    withAnimation(filterMotion) { period = option }
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? palette.ink : palette.subtle)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(palette.accent.opacity(0.15))
                                    .matchedGeometryEffect(id: "period", in: periodHighlight)
                                    .transition(.identity)
                            }
                        }
                }
                .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 14, pressScale: 1))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("aer-history-period-\(option.rawValue)")
                .inspectTabsLayout("history-period-\(option.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("Date range"))
        .accessibilityValue(period.title)
        .accessibilityIdentifier("aer-history-period")
    }

    private var filterButton: some View {
        let label = AerL10n.string(filtersVisible ? "Hide filter" : "Show filter")
        return Button {
            withAnimation(filterMotion) {
                filtersVisible.toggle()
                if !filtersVisible { period = .all }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 15))
                .foregroundStyle(period == .all ? palette.ink : palette.accent)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(AerControlButtonStyle(palette: palette, selected: filtersVisible || period != .all, pressScale: 1))
        .accessibilityLabel(label)
        .accessibilityValue(period.title)
        .accessibilityIdentifier("aer-history-filter")
        .inspectTabsLayout("history-filter")
        .help(label + " · " + period.title)
    }

    @ViewBuilder private var results: some View {
        let sections = Self.sections(model.history, query: query, period: period)
        if sections.isEmpty {
            empty(AerText.noResults)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(sections, id: \.day) { section in
                        Text(dayLabel(section.day))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.subtle)
                            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.visits) { visit in row(visit) }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .id(query).id(period)
        }
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return AerL10n.string("Today") }
        if calendar.isDateInYesterday(day) { return AerL10n.string("Yesterday") }
        return day.formatted(.dateTime.day().month(.wide).year().locale(locale))
    }

    private func row(_ visit: Visit) -> some View {
        let url = URL(string: visit.url)
        let domain = url?.host ?? visit.url
        let icon = model.homeSiteIcon(Bookmark(id: visit.id, title: visit.title, url: visit.url))
        let time = Date(timeIntervalSince1970: visit.visitedAt).formatted(.dateTime.hour().minute().locale(locale))
        return Button {
            guard let url else { return }
            model.panel = nil
            model.navigate(url)
        } label: {
            HStack(spacing: 10) {
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                    } else {
                        AerIcon(.history).foregroundStyle(palette.subtle)
                    }
                }
                .frame(width: 17, height: 17).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(visit.title.isEmpty ? domain : visit.title).font(.system(size: 13, weight: .medium))
                    Text(visit.title.isEmpty ? visit.url : domain).font(.system(size: 11)).foregroundStyle(palette.subtle)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                Text(time).font(.system(size: 11).monospacedDigit()).foregroundStyle(palette.subtle).fixedSize()
            }
            .padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
        }
        .help(visit.url)
        .accessibilityLabel("\(visit.title), \(visit.url), \(time)")
    }

    private var clearControls: some View {
        HStack {
            if confirmingClear {
                Text(AerL10n.string("Clear all history?"))
                Spacer()
                Button(AerL10n.string("Cancel")) { confirmingClear = false }
                Button(role: .destructive) {
                    confirmingClear = false
                    model.clearHistory()
                } label: {
                    Text(AerL10n.string("Clear")).foregroundStyle(.red).padding(6)
                }
            } else {
                Spacer()
                Button { confirmingClear = true } label: {
                    Text(AerText.clearHistory).foregroundStyle(palette.subtle).padding(6)
                }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12).frame(height: 40)
        .overlay(alignment: .top) { Rectangle().fill(palette.rule).frame(height: 0.5) }
    }

    private func empty(_ text: String) -> some View {
        VStack(spacing: 10) {
            AerIcon(.history).frame(width: 26, height: 26).accessibilityHidden(true)
            Text(text).font(.system(size: 13))
        }
        .foregroundStyle(palette.subtle)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
