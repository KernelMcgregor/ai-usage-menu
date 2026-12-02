import AppKit
import Charts
import SwiftUI

/// Keeps the latest ledger snapshot and the project rules, and makes reports for the popover strip
/// and the analytics window.
@MainActor
final class TokenStats: ObservableObject {
    @Published private(set) var snapshot: LedgerSnapshot?
    @Published private(set) var reading = false
    /// Renames and merges, kept in user defaults. Changing them regroups all past tokens too.
    @Published var rules: [ProjectRule] {
        didSet {
            reports.removeAll()
            if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: Self.rulesKey) }
        }
    }
    static let rulesKey = "projectRules"
    private let ledger: TokenLedger
    private let defaults: UserDefaults
    private var lastRead = Date.distantPast
    private var reports: [String: TokenReport] = [:]

    init(ledger: TokenLedger = TokenLedger(), defaults: UserDefaults = .standard) {
        self.ledger = ledger
        self.defaults = defaults
        rules = defaults.data(forKey: Self.rulesKey).flatMap { try? JSONDecoder().decode([ProjectRule].self, from: $0) } ?? []
    }

    var grouping: ProjectGrouping { ProjectGrouping(rules: rules) }

    /// Everything, for the popover strip.
    var report: TokenReport? { report(for: nil) }

    /// A report limited to one project, or everything for nil. Kept until the next read or rule change.
    func report(for project: String?) -> TokenReport? {
        guard let snapshot else { return nil }
        let key = project.map { "project:" + $0 } ?? "all"
        if let kept = reports[key] { return kept }
        let made = TokenReport(snapshot: snapshot, grouping: grouping, project: project)
        reports[key] = made
        return made
    }

    /// Every folder Claude Code ran in, where it is grouped and its tokens, biggest first.
    var placements: [(folder: String, place: ProjectGrouping.Place, tokens: Int)] {
        guard let snapshot else { return [] }
        var totals: [String: Int] = [:]
        for bucket in snapshot.buckets { totals[bucket.folder, default: 0] += bucket.counts.total }
        let grouping = grouping
        return totals.sorted { $0.value > $1.value }.map { ($0.key, grouping.place($0.key), $0.value) }
    }

    /// Reads new transcript lines in the background unless the last read is newer than `age` seconds.
    func refresh(ifOlderThan age: TimeInterval = 0) {
        guard !reading, Date().timeIntervalSince(lastRead) >= age else { return }
        reading = true
        Task {
            let fresh = await ledger.refresh()
            reports.removeAll()
            snapshot = fresh
            lastRead = Date()
            reading = false
        }
    }
}

// MARK: - Chart colors

extension Color {
    /// A color with its own light and dark step, for chart marks.
    static func chart(light: UInt32, dark: UInt32) -> Color {
        func make(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? make(dark) : make(light)
        })
    }
}

/// The four token kinds, in a fixed order with colorblind-checked steps for light and dark.
enum TokenKind: String, CaseIterable, Identifiable {
    case input = "Input"
    case cacheWrite = "Cache writes"
    case cacheRead = "Cache reads"
    case output = "Output"

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .input: return .chart(light: 0x2a78d6, dark: 0x3987e5)
        case .cacheWrite: return .chart(light: 0xeb6834, dark: 0xd95926)
        case .cacheRead: return .chart(light: 0x1baf7a, dark: 0x199e70)
        case .output: return .chart(light: 0xeda100, dark: 0xc98500)
        }
    }

    func value(_ counts: TokenCounts) -> Int {
        switch self {
        case .input: return counts.input
        case .cacheWrite: return counts.cacheWrite
        case .cacheRead: return counts.cacheRead
        case .output: return counts.output
        }
    }
}

// MARK: - Window content

struct AnalyticsView: View {
    @ObservedObject var stats: TokenStats
    @State private var metric: TokenMetric = .all
    @State private var project: String?
    @State private var editingRules = false
    @State private var selected: SessionSummary?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let report = stats.report(for: project), !report.days.isEmpty {
                ScrollView {
                    AnalyticsContent(report: report, metric: metric) { selected = $0 }.padding(20)
                }
            } else if stats.report != nil {
                placeholder("No Claude Code activity yet", detail: "Token analytics appear after your first Claude Code session on this Mac.")
            } else {
                placeholder("Reading your Claude Code history…", detail: "The first read goes through every transcript, so it can take a few seconds.", progress: true)
            }
        }
        .foregroundStyle(Color("text"))
        .background(Color("background"))
        .frame(minWidth: 760, minHeight: 560)
        .sheet(isPresented: $editingRules) {
            ProjectRulesView(stats: stats) { editingRules = false }
        }
        .sheet(item: $selected) { session in
            SessionDetailView(session: session) { selected = nil }
        }
        .onChange(of: stats.rules) { _ in
            // A rule can rename the project being shown; fall back to everything.
            if let project, stats.report?.projects.contains(where: { $0.name == project }) != true { self.project = nil }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            KitIcon(name: "BrandMark", size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("Token Analytics").font(.system(size: 16, weight: .bold))
                Text(subtitle).font(.caption).foregroundStyle(Color("textSecondary"))
            }
            Spacer()
            Picker("Project", selection: $project) {
                Text("All projects").tag(String?.none)
                Divider()
                ForEach(stats.report?.projects ?? []) { item in
                    Text(item.name).tag(Optional(item.name))
                }
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
            .help("Show one project in every chart")
            Button("Rules…") { editingRules = true }
                .buttonStyle(.borderless).help("Rename projects or merge folders into one")
            Picker("Count", selection: $metric) {
                ForEach(TokenMetric.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Cache reads are the conversation re-read on every turn, usually most of the total. Leave them out to see the new work on each request.")
            Button { stats.refresh() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless).disabled(stats.reading).help("Refresh")
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var subtitle: String {
        guard let report = stats.report(for: project), let first = report.firstDay else { return "Claude Code on this Mac" }
        return (project ?? "Claude Code on this Mac") + " since \(first.formatted(.dateTime.month(.abbreviated).day().year())) · updated \(report.generated.formatted(date: .omitted, time: .shortened))"
    }

    private func placeholder(_ title: String, detail: String, progress: Bool = false) -> some View {
        VStack(spacing: 10) {
            if progress { ProgressView().controlSize(.small) }
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(Color("textSecondary")).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
    }
}

private struct AnalyticsContent: View {
    let report: TokenReport
    let metric: TokenMetric
    var select: (SessionSummary) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // When: totals, days and hours.
            Group {
                KPIRow(report: report, metric: metric)
                CalendarCard(report: report, metric: metric)
                TrendCard(report: report, metric: metric)
                FocusTimelineCard(report: report)
                HStack(alignment: .top, spacing: 16) {
                    HourCard(report: report, metric: metric)
                    WeekdayCard(report: report, metric: metric)
                }
                PunchCard(report: report, metric: metric)
            }
            // Where: projects, branches and sessions.
            Group {
                HStack(alignment: .top, spacing: 16) {
                    ProjectsCard(report: report, metric: metric)
                    RankedCard(title: "Models", subtitle: "Tokens and estimated API cost by model", items: report.models, metric: metric, limit: 6)
                }
                BranchesCard(report: report, metric: metric)
                BloatCard(report: report, select: select)
                SessionsCard(report: report, select: select)
            }
            HStack(alignment: .top, spacing: 16) {
                RecordsCard(report: report, metric: metric)
                MixCard(counts: report.lifetime)
            }
            Text(footnote).font(.caption).foregroundStyle(Color("textSecondary")).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footnote: String {
        var text = "Read from Claude Code's transcripts on this Mac and kept in a local ledger, so totals outlast Claude Code's 30-day cleanup. Costs are estimates at Claude API list prices; a Pro, Max or Team plan isn't billed per token."
        if !report.unpricedModels.isEmpty { text += " No price known for: " + report.unpricedModels.joined(separator: ", ") + "." }
        return text
    }
}

// MARK: - Shared pieces

private struct Card<Content: View>: View {
    let title: String
    var subtitle: String?
    var trailing: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .bold))
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(Color("textSecondary")) }
                }
                Spacer(minLength: 8)
                if let trailing { Text(trailing).font(.caption.monospacedDigit()).foregroundStyle(Color("textSecondary")) }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color("surface"), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// One hue, light to dark, for magnitude. Level 0 is an empty cell.
private struct HeatScale {
    let thresholds: [Int]

    /// Steps at the quartiles of the non-zero values, so one huge day doesn't wash out the rest.
    init(values: [Int]) {
        let nonZero = values.filter { $0 > 0 }.sorted()
        guard !nonZero.isEmpty else { thresholds = []; return }
        thresholds = [0.25, 0.5, 0.75].map { nonZero[min(nonZero.count - 1, Int(Double(nonZero.count) * $0))] }
    }

    func level(_ value: Int) -> Int {
        guard value > 0 else { return 0 }
        return 1 + thresholds.filter { value > $0 }.count
    }

    static func color(_ level: Int) -> Color {
        level == 0 ? Color("border").opacity(0.18) : Color("violet").opacity([0, 0.28, 0.5, 0.75, 1][level])
    }
}

private struct HeatLegend: View {
    var body: some View {
        HStack(spacing: 3) {
            Text("Less")
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2).fill(HeatScale.color(level)).frame(width: 10, height: 10)
            }
            Text("More")
        }.font(.caption2).foregroundStyle(Color("textSecondary"))
    }
}

private func change(_ now: Int, _ before: Int, _ label: String) -> String {
    guard before > 0 else { return now > 0 ? "New since " + label : "–" }
    let percent = Int(((Double(now) / Double(before)) - 1) * 100)
    return (percent >= 0 ? "▲ \(percent)%" : "▼ \(-percent)%") + " vs " + label
}

private func hourName(_ hour: Int) -> String {
    let suffix = hour < 12 ? "a" : "p"
    let value = hour % 12 == 0 ? 12 : hour % 12
    return "\(value)\(suffix)"
}

private func weekdayOrder(_ calendar: Calendar) -> [Int] {
    (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 }
}

// MARK: - KPI tiles

private struct KPIRow: View {
    let report: TokenReport
    let metric: TokenMetric

    var body: some View {
        let value = metric.value
        HStack(spacing: 12) {
            Tile(label: "Today", value: value(report.today).compactTokens,
                 detail: "Yesterday " + value(report.yesterday).compactTokens)
            Tile(label: "This week", value: value(report.thisWeek).compactTokens,
                 detail: change(value(report.thisWeek), value(report.lastWeekToDate), "last week"))
            Tile(label: "This month", value: value(report.thisMonth).compactTokens,
                 detail: change(value(report.thisMonth), value(report.lastMonthToDate), "last month"))
            Tile(label: "Lifetime", value: value(report.lifetime).compactTokens,
                 detail: "\(report.messages.formatted()) messages")
            Tile(label: "Est. API cost", value: report.costLifetime.dollars,
                 detail: "Month on pace for " + report.projectedMonthCost.dollars)
            Tile(label: "Streak", value: "\(report.currentStreak) day" + (report.currentStreak == 1 ? "" : "s"),
                 detail: "Longest \(report.longestStreak) · \(report.activeDays) active days")
        }.fixedSize(horizontal: false, vertical: true)
    }
}

private struct Tile: View {
    let label: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Color("textSecondary"))
            Text(value).font(.system(size: 22, weight: .bold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            Text(detail).font(.caption2).foregroundStyle(Color("textSecondary")).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color("surface"), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Calendar heatmap

private struct CalendarCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var hovered: DayTotal?
    private let cell: CGFloat = 13
    private let gap: CGFloat = 3

    var body: some View {
        let calendar = report.calendar
        let byDay = Dictionary(uniqueKeysWithValues: report.days.map { ($0.date, $0) })
        let scale = HeatScale(values: report.days.map { metric.value($0.counts) })
        let weeks = columns(calendar)
        Card(title: "Calendar", subtitle: "Tokens per day", trailing: hoverText) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: gap) {
                        ForEach(weeks.indices, id: \.self) { index in
                            let start = weeks[index]
                            let label = calendar.component(.day, from: start) <= 7 ? start.formatted(.dateTime.month(.abbreviated)) : ""
                            Text(label).font(.caption2).foregroundStyle(Color("textSecondary"))
                                .fixedSize().frame(width: cell, alignment: .leading)
                        }
                    }
                    HStack(alignment: .top, spacing: gap) {
                        ForEach(weeks.indices, id: \.self) { index in
                            VStack(spacing: gap) {
                                ForEach(0..<7, id: \.self) { offset in
                                    let date = calendar.date(byAdding: .day, value: offset, to: weeks[index])!
                                    let day = byDay[date]
                                    let future = date > report.generated
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(future ? Color.clear : HeatScale.color(scale.level(day.map { metric.value($0.counts) } ?? 0)))
                                        .frame(width: cell, height: cell)
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color("text").opacity(hovered?.date == date ? 0.8 : 0), lineWidth: 1.5))
                                        .onHover { inside in
                                            if inside { hovered = day ?? DayTotal(date: date, counts: .zero, cost: 0, messages: 0) }
                                            else if hovered?.date == date { hovered = nil }
                                        }
                                        .help(tooltip(date, day))
                                }
                            }
                        }
                    }
                }
            }
            HStack {
                if let best = report.biggestDay(metric) {
                    Text("Biggest day: \(best.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())), \(metric.value(best.counts).compactTokens)")
                        .font(.caption).foregroundStyle(Color("textSecondary"))
                }
                Spacer()
                HeatLegend()
            }
        }
    }

    private var hoverText: String? {
        guard let hovered else { return nil }
        return hovered.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) + " · " + metric.value(hovered.counts).compactTokens + " tokens · " + hovered.cost.dollars
    }

    /// Week starts for the last year, through this week.
    private func columns(_ calendar: Calendar) -> [Date] {
        let thisWeek = calendar.dateInterval(of: .weekOfYear, for: report.generated)!.start
        var week = calendar.date(byAdding: .weekOfYear, value: -52, to: thisWeek)!
        var result: [Date] = []
        while week <= thisWeek {
            result.append(week)
            week = calendar.date(byAdding: .weekOfYear, value: 1, to: week)!
        }
        return result
    }

    private func tooltip(_ date: Date, _ day: DayTotal?) -> String {
        let name = date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        guard let day, !day.counts.isEmpty else { return name + ": no tokens" }
        return "\(name)\n\(day.counts.total.compactTokens) tokens (\(day.counts.fresh.compactTokens) without cache reads, \(day.counts.output.compactTokens) output)\n\(day.messages.formatted()) messages · \(day.cost.dollars)"
    }
}

// MARK: - Daily trend

private struct TrendCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var range = 30
    @State private var hovered: Date?

    var body: some View {
        let days = range == 0 ? report.days : Array(report.days.suffix(range))
        let averages = TokenReport.movingAverage(report.days.map { metric.value($0.counts) }, window: 7).suffix(days.count)
        let points = zip(days, averages).map { TrendPoint(day: $0.0, average: $0.1) }
        Card(title: "Daily tokens", subtitle: "Bars are each day; the line is the 7-day average", trailing: hoverText(points)) {
            Picker("Range", selection: $range) {
                Text("30 days").tag(30)
                Text("90 days").tag(90)
                Text("All").tag(0)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Chart {
                ForEach(points) { point in
                    let day = point.day
                    BarMark(x: .value("Day", day.date, unit: .day), y: .value("Tokens", Double(metric.value(day.counts))))
                        .foregroundStyle(by: .value("Series", "Daily"))
                        .cornerRadius(2)
                        .opacity(hovered == nil || hovered == day.date ? 1 : 0.55)
                    LineMark(x: .value("Day", day.date, unit: .day), y: .value("Tokens", point.average))
                        .foregroundStyle(by: .value("Series", "7-day average"))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.monotone)
                }
            }
            .chartForegroundStyleScale(["Daily": Color("violet"), "7-day average": Color("text").opacity(0.7)])
            .chartLegend(position: .top, alignment: .trailing)
            .chartYAxis { AxisMarks { value in
                AxisGridLine().foregroundStyle(Color("border").opacity(0.4))
                AxisValueLabel { if let number = value.as(Double.self) { Text(number.compactTokens) } }
            } }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(Color.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let x = location.x - geometry[proxy.plotAreaFrame].origin.x
                                hovered = (proxy.value(atX: x) as Date?).map { report.calendar.startOfDay(for: $0) }
                            case .ended:
                                hovered = nil
                            }
                        }
                }
            }
            .frame(height: 220)
        }
    }

    private func hoverText(_ points: [TrendPoint]) -> String? {
        guard let hovered, let point = points.first(where: { $0.day.date == hovered }) else {
            return "Last 7 days: \(report.dailyAverage(metric, lastDays: 7).compactTokens)/day"
        }
        return hovered.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + " · " + metric.value(point.day.counts).compactTokens + " · 7-day avg " + point.average.compactTokens
    }
}

private struct TrendPoint: Identifiable {
    let day: DayTotal
    let average: Double
    var id: Date { day.date }
}

// MARK: - Hour of day and weekday

private struct HourCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var hovered: Int?

    var body: some View {
        let hours = report.hourOfDay(metric)
        let peak = report.peakHour(metric)
        Card(title: "Time of day", subtitle: "Average tokens per day in each hour",
             trailing: hovered.map { "\(hourName($0)) · \(hours[$0].compactTokens)/day" } ?? peak.map { "Peak \(hourName($0))" }) {
            Chart {
                ForEach(0..<24, id: \.self) { hour in
                    bar(hour, hours[hour])
                }
            }
            .chartXScale(domain: 0...24)
            .chartXAxis { AxisMarks(values: [0.5, 6.5, 12.5, 18.5]) { value in
                AxisValueLabel { if let hour = value.as(Double.self) { Text(hourName(Int(hour))) } }
            } }
            .chartYAxis { AxisMarks { value in
                AxisGridLine().foregroundStyle(Color("border").opacity(0.4))
                AxisValueLabel { if let number = value.as(Double.self) { Text(number.compactTokens) } }
            } }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(Color.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let x = location.x - geometry[proxy.plotAreaFrame].origin.x
                                hovered = (proxy.value(atX: x) as Double?).map { min(23, max(0, Int($0.rounded(.down)))) }
                            case .ended:
                                hovered = nil
                            }
                        }
                }
            }
            .frame(height: 170)
        }
    }

    /// One hour's bar, spanning most of its hour and rising from zero.
    private func bar(_ hour: Int, _ value: Double) -> some ChartContent {
        let start = Double(hour) + 0.12
        let end = Double(hour) + 0.88
        let faded = hovered != nil && hovered != hour
        return RectangleMark(xStart: .value("Hour", start), xEnd: .value("Hour", end),
                             yStart: .value("Tokens", 0.0), yEnd: .value("Tokens", value))
            .foregroundStyle(Color("violet").opacity(faded ? 0.55 : 1))
            .cornerRadius(2)
    }
}

private struct WeekdayCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var hovered: String?

    var body: some View {
        let averages = report.weekdayAverages(metric)
        let names = report.calendar.shortWeekdaySymbols
        let order = weekdayOrder(report.calendar)
        let peak = report.peakWeekday(metric)
        Card(title: "Day of week", subtitle: "Average tokens on each weekday",
             trailing: hovered.flatMap { name in names.firstIndex(of: name).map { "\(name) · \(averages[$0].compactTokens)/day" } } ?? peak.map { "Peak \(report.calendar.weekdaySymbols[$0])" }) {
            Chart {
                ForEach(order, id: \.self) { weekday in
                    BarMark(x: .value("Day", names[weekday]), y: .value("Tokens", averages[weekday]), width: .ratio(0.7))
                        .foregroundStyle(Color("violet").opacity(hovered == nil || hovered == names[weekday] ? 1 : 0.55))
                        .cornerRadius(2)
                }
            }
            .chartYAxis { AxisMarks { value in
                AxisGridLine().foregroundStyle(Color("border").opacity(0.4))
                AxisValueLabel { if let number = value.as(Double.self) { Text(number.compactTokens) } }
            } }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(Color.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                hovered = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].origin.x) as String?
                            case .ended:
                                hovered = nil
                            }
                        }
                }
            }
            .frame(height: 170)
        }
    }
}

// MARK: - Weekday × hour

private struct PunchCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var hovered: (weekday: Int, hour: Int)?

    var body: some View {
        let values = report.grid.map { $0.map(metric.value) }
        let scale = HeatScale(values: values.flatMap { $0 })
        let names = report.calendar.shortWeekdaySymbols
        Card(title: "When you work", subtitle: "Total tokens by weekday and hour, all time", trailing: hoverText(values)) {
            VStack(spacing: 3) {
                ForEach(weekdayOrder(report.calendar), id: \.self) { weekday in
                    HStack(spacing: 3) {
                        Text(names[weekday]).font(.caption2).foregroundStyle(Color("textSecondary")).frame(width: 34, alignment: .leading)
                        ForEach(0..<24, id: \.self) { hour in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(HeatScale.color(scale.level(values[weekday][hour])))
                                .frame(maxWidth: .infinity).frame(height: 18)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color("text").opacity(hovered?.weekday == weekday && hovered?.hour == hour ? 0.8 : 0), lineWidth: 1.5))
                                .onHover { inside in
                                    if inside { hovered = (weekday, hour) }
                                    else if hovered?.weekday == weekday && hovered?.hour == hour { hovered = nil }
                                }
                        }
                    }
                }
                HStack(spacing: 3) {
                    Spacer().frame(width: 34)
                    ForEach(0..<24, id: \.self) { hour in
                        Text(hour % 3 == 0 ? hourName(hour) : "").font(.caption2).foregroundStyle(Color("textSecondary")).frame(maxWidth: .infinity)
                    }
                }
                HStack { Spacer(); HeatLegend() }.padding(.top, 4)
            }
        }
    }

    private func hoverText(_ values: [[Int]]) -> String? {
        guard let hovered else { return nil }
        return report.calendar.weekdaySymbols[hovered.weekday] + " " + hourName(hovered.hour) + " · " + values[hovered.weekday][hovered.hour].compactTokens
    }
}

// MARK: - Models and projects

private struct RankedCard: View {
    let title: String
    let subtitle: String
    let items: [RankedUsage]
    let metric: TokenMetric
    let limit: Int

    var body: some View {
        let rows = folded()
        let top = rows.map { metric.value($0.counts) }.max() ?? 1
        let sum = max(1, rows.reduce(0) { $0 + metric.value($1.counts) })
        Card(title: title, subtitle: subtitle) {
            VStack(spacing: 10) {
                ForEach(rows) { item in
                    UsageRow(name: item.name, counts: item.counts, cost: item.cost, messages: item.messages, metric: metric, top: top, sum: sum)
                }
            }
        }
    }

    /// The top items by the selected metric, the rest folded into "Other".
    private func folded() -> [RankedUsage] {
        let sorted = items.sorted { metric.value($0.counts) > metric.value($1.counts) }
        guard sorted.count > limit else { return sorted }
        var other = RankedUsage(name: "Other (\(sorted.count - limit + 1))", counts: .zero, cost: 0, messages: 0)
        for item in sorted.dropFirst(limit - 1) {
            other.counts += item.counts
            other.cost += item.cost
            other.messages += item.messages
        }
        return Array(sorted.prefix(limit - 1)) + [other]
    }
}

/// One name with its tokens, share, cost and a bar scaled to the largest row.
private struct UsageRow: View {
    let name: String
    let counts: TokenCounts
    let cost: Double
    let messages: Int
    let metric: TokenMetric
    let top: Int
    let sum: Int
    var expandable: Bool? = nil
    var nested = false

    var body: some View {
        let value = metric.value(counts)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let expandable {
                    Image(systemName: expandable ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(Color("textSecondary")).frame(width: 10)
                }
                Text(name).font(nested ? .caption : .caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(value.compactTokens).font(.caption.monospacedDigit().bold())
                Text("\(Int((Double(value) / Double(max(sum, 1)) * 100).rounded()))% · \(cost.dollars)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color("textSecondary")).frame(minWidth: 82, alignment: .trailing)
            }
            GeometryReader { geometry in
                Capsule().fill(Color("border").opacity(0.3)).overlay(alignment: .leading) {
                    Capsule().fill(Color("violet").opacity(nested ? 0.6 : 1))
                        .frame(width: max(3, geometry.size.width * Double(value) / Double(max(top, 1))))
                }
            }.frame(height: nested ? 3 : 5)
        }
        .padding(.leading, nested ? 16 : 0)
        .contentShape(Rectangle())
        .help("\(name): \(counts.total.formatted()) tokens in \(messages.formatted()) messages · \(cost.dollars) at API prices")
    }
}

/// Projects, each opening to its repos. Filtered to one project, it lists that project's repos.
private struct ProjectsCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var expanded: Set<String> = []
    private let limit = 8

    var body: some View {
        if let name = report.project, let project = report.projects.first {
            let repos = project.repos.sorted { metric.value($0.counts) > metric.value($1.counts) }
            let top = repos.map { metric.value($0.counts) }.max() ?? 1
            Card(title: "Repos in \(name)", subtitle: "\(project.cost.dollars) at API prices across \(repos.count) folder" + (repos.count == 1 ? "" : "s")) {
                VStack(spacing: 10) {
                    ForEach(repos) { repo in
                        UsageRow(name: repo.name, counts: repo.counts, cost: repo.cost, messages: repo.messages, metric: metric,
                                 top: top, sum: metric.value(project.counts))
                    }
                }
            }
        } else {
            let sorted = report.projects.sorted { metric.value($0.counts) > metric.value($1.counts) }
            let shown = Array(sorted.prefix(limit))
            let rest = sorted.dropFirst(limit)
            let top = shown.map { metric.value($0.counts) }.max() ?? 1
            let sum = sorted.reduce(0) { $0 + metric.value($1.counts) }
            Card(title: "Projects", subtitle: "Click a project to see its repos") {
                VStack(spacing: 10) {
                    ForEach(shown) { project in
                        let open = expanded.contains(project.name)
                        UsageRow(name: project.name, counts: project.counts, cost: project.cost, messages: project.messages, metric: metric,
                                 top: top, sum: sum, expandable: open)
                            .onTapGesture {
                                if open { expanded.remove(project.name) } else { expanded.insert(project.name) }
                            }
                        if open {
                            let repos = project.repos.sorted { metric.value($0.counts) > metric.value($1.counts) }
                            ForEach(repos) { repo in
                                UsageRow(name: repo.name, counts: repo.counts, cost: repo.cost, messages: repo.messages, metric: metric,
                                         top: top, sum: sum, nested: true)
                            }
                        }
                    }
                    if !rest.isEmpty {
                        let counts = rest.reduce(TokenCounts.zero) { $0 + $1.counts }
                        UsageRow(name: "Other (\(rest.count))", counts: counts, cost: rest.reduce(0) { $0 + $1.cost },
                                 messages: rest.reduce(0) { $0 + $1.messages }, metric: metric, top: top, sum: sum)
                    }
                }
            }
        }
    }
}

// MARK: - Project rules

/// Rename projects and merge folders, with a live list of where each folder goes.
struct ProjectRulesView: View {
    @ObservedObject var stats: TokenStats
    var done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project rules").font(.headline)
            Text("Projects are found automatically: the folder inside Downloads, code, Developer or a similar folder is the project, and the folder inside that is the repo. Add a rule to rename a project or merge folders into one. * matches anything, and case doesn't matter.")
                .font(.caption).foregroundStyle(Color("textSecondary")).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                ForEach($stats.rules) { $rule in
                    HStack(spacing: 8) {
                        TextField("Folder or pattern, like ethyra-* or newsroom", text: $rule.pattern)
                        Image(systemName: "arrow.right").foregroundStyle(Color("textSecondary"))
                        TextField("Project name, like Open Newsroom", text: $rule.project)
                        Button {
                            stats.rules.removeAll { $0.id == rule.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove this rule")
                    }
                }
                HStack {
                    Button("Add Rule") { stats.rules.append(ProjectRule(pattern: "", project: "")) }
                    Spacer()
                }
            }
            .textFieldStyle(.roundedBorder)
            Divider()
            Text("Where your folders go").font(.subheadline.bold())
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(stats.placements, id: \.folder) { item in
                        HStack(spacing: 8) {
                            Text(item.folder).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(Color("textSecondary"))
                            Text(item.place.project + (item.place.repo.map { " / " + $0 } ?? ""))
                                .font(.caption.weight(.semibold)).lineLimit(1).frame(width: 230, alignment: .leading)
                            Text(item.tokens.compactTokens).font(.caption.monospacedDigit()).foregroundStyle(Color("textSecondary"))
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }.frame(height: 240)
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }
}

// MARK: - Records

private struct RecordsCard: View {
    let report: TokenReport
    let metric: TokenMetric

    var body: some View {
        Card(title: "Records", subtitle: "Highlights from your history") {
            VStack(spacing: 0) {
                if let day = report.biggestDay(metric) {
                    row("Biggest day", metric.value(day.counts).compactTokens, day.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()))
                }
                if let hour = report.busiestHour {
                    row("Busiest hour", hour.counts.total.compactTokens, hour.date.formatted(.dateTime.month(.abbreviated).day().hour()))
                }
                if let best = report.biggestSession {
                    row("Biggest session", best.session.counts.total.compactTokens,
                        "\(report.grouping.place(best.session.folder).project), \(best.session.start.formatted(.dateTime.month(.abbreviated).day())) · \(best.session.messages.formatted()) messages")
                }
                row("Longest streak", "\(report.longestStreak) days", "Current: \(report.currentStreak)")
                if let hour = report.peakHour(metric), let weekday = report.peakWeekday(metric) {
                    row("Most active", hourName(hour), "around this hour, and on \(report.calendar.weekdaySymbols[weekday])s")
                }
                row("Average active day", activeAverage.compactTokens, "over \(report.activeDays) days with any tokens")
                let words = Double(report.lifetime.output) * 0.75
                row("Words written", words.compactTokens, "about \(Int((words / 90_000).rounded()).formatted()) novels of Claude output")
            }
        }
    }

    private var activeAverage: Double {
        report.activeDays == 0 ? 0 : Double(metric.value(report.lifetime)) / Double(report.activeDays)
    }

    private func row(_ label: String, _ value: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.caption).foregroundStyle(Color("textSecondary")).frame(width: 118, alignment: .leading)
            Text(value).font(.callout.monospacedDigit().bold())
            Text(detail).font(.caption).foregroundStyle(Color("textSecondary")).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }.padding(.vertical, 5)
    }
}

// MARK: - Token mix

private struct MixCard: View {
    let counts: TokenCounts

    var body: some View {
        let total = max(1, counts.total)
        Card(title: "Token mix", subtitle: "What your lifetime tokens are made of") {
            GeometryReader { geometry in
                let kinds = TokenKind.allCases.filter { $0.value(counts) > 0 }
                let gaps = CGFloat(max(0, kinds.count - 1)) * 2
                HStack(spacing: 2) {
                    ForEach(kinds) { kind in
                        RoundedRectangle(cornerRadius: 3).fill(kind.color)
                            .frame(width: max(3, (geometry.size.width - gaps) * Double(kind.value(counts)) / Double(total)))
                    }
                }
            }.frame(height: 14)
            VStack(spacing: 6) {
                ForEach(TokenKind.allCases) { kind in
                    let value = kind.value(counts)
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(kind.color).frame(width: 10, height: 10)
                        Text(kind.rawValue).font(.caption)
                        Spacer()
                        Text(value.compactTokens).font(.caption.monospacedDigit().bold())
                        Text(String(format: "%.1f%%", Double(value) / Double(total) * 100))
                            .font(.caption.monospacedDigit()).foregroundStyle(Color("textSecondary")).frame(width: 48, alignment: .trailing)
                    }
                }
            }
            Divider()
            HStack(spacing: 18) {
                stat("Cache hit rate", String(format: "%.1f%%", counts.cacheHitRate * 100), "of input came from the cache")
                stat("Output per 1K in", String(format: "%.1f", Double(counts.output) / Double(max(1, counts.input + counts.cacheRead + counts.cacheWrite)) * 1000), "output tokens per thousand input")
            }
        }
    }

    private func stat(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(Color("textSecondary"))
            Text(value).font(.system(size: 18, weight: .bold).monospacedDigit())
            Text(detail).font(.caption2).foregroundStyle(Color("textSecondary"))
        }
    }
}

// MARK: - Popover strip

/// Today, this week and lifetime tokens under the Claude limits, with a button to the analytics window.
struct TokenSummaryStrip: View {
    @ObservedObject var stats: TokenStats
    var open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) { figures }
            if let live = stats.report?.liveBloat() {
                Label("\(live.title) is re-reading \(live.points.last?.context.compactTokens ?? "") tokens every turn. Starting fresh (/clear) would make each turn far cheaper.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(Color("textSecondary")).fixedSize(horizontal: false, vertical: true)
                    .symbolRenderingMode(.multicolor)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color("surface"), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var figures: some View {
            if let report = stats.report {
                figure("Today", report.today.total.compactTokens)
                figure("This week", report.thisWeek.total.compactTokens)
                figure("Lifetime", report.lifetime.total.compactTokens)
            } else {
                Text("Reading token history…").font(.caption).foregroundStyle(Color("textSecondary"))
                Spacer()
            }
            Button(action: open) {
                HStack(spacing: 4) { Text("Analytics"); Image(systemName: "chart.bar.xaxis") }.fixedSize()
            }
            .buttonStyle(SecondaryButtonStyle()).help("Open Token Analytics (⌘⇧A)")
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(Color("textSecondary"))
            Text(value).font(.system(size: 14, weight: .bold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value) tokens")
    }
}

// MARK: - Focus timeline

/// The last two weeks, hour by hour, colored by the project (or repo) that used the most tokens.
private struct FocusTimelineCard: View {
    let report: TokenReport
    @State private var hovered: (day: Date, hour: Int)?
    /// The first three categories get a color; the rest share gray.
    private static let colors: [Color] = [TokenKind.input.color, TokenKind.cacheWrite.color, TokenKind.cacheRead.color]

    var body: some View {
        let named = Array(report.timelineCategories.prefix(3))
        let scale = HeatScale(values: report.timeline.flatMap { $0.hours.map { $0.values.reduce(0, +) } })
        Card(title: "Focus timeline", subtitle: report.project == nil ? "Which project had your attention, hour by hour" : "Which repo had your attention, hour by hour",
             trailing: hoverText) {
            VStack(spacing: 3) {
                ForEach(report.timeline.reversed()) { day in
                    HStack(spacing: 3) {
                        Text(day.date.formatted(.dateTime.weekday(.abbreviated).day())).font(.caption2).foregroundStyle(Color("textSecondary"))
                            .frame(width: 44, alignment: .leading)
                        ForEach(0..<24, id: \.self) { hour in
                            let cell = day.hours[hour]
                            let total = cell.values.reduce(0, +)
                            let top = cell.max { $0.value < $1.value }?.key
                            RoundedRectangle(cornerRadius: 3)
                                .fill(total == 0 ? Color("border").opacity(0.18) : color(top, named).opacity([0, 0.4, 0.6, 0.8, 1][scale.level(total)]))
                                .frame(maxWidth: .infinity).frame(height: 14)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color("text").opacity(hovered?.day == day.date && hovered?.hour == hour ? 0.8 : 0), lineWidth: 1.5))
                                .onHover { inside in
                                    if inside { hovered = (day.date, hour) }
                                    else if hovered?.day == day.date && hovered?.hour == hour { hovered = nil }
                                }
                        }
                    }
                }
                HStack(spacing: 3) {
                    Spacer().frame(width: 44)
                    ForEach(0..<24, id: \.self) { hour in
                        Text(hour % 3 == 0 ? hourName(hour) : "").font(.caption2).foregroundStyle(Color("textSecondary")).frame(maxWidth: .infinity)
                    }
                }
                HStack(spacing: 14) {
                    ForEach(Array(named.enumerated()), id: \.offset) { index, name in
                        legend(Self.colors[index], name)
                    }
                    if report.timelineCategories.count > 3 { legend(Color("textSecondary").opacity(0.6), "Other") }
                    Spacer()
                    Text("Darker means more tokens").font(.caption2).foregroundStyle(Color("textSecondary"))
                }.padding(.top, 6)
            }
        }
    }

    private func color(_ category: String?, _ named: [String]) -> Color {
        guard let category, let index = named.firstIndex(of: category) else { return Color("textSecondary").opacity(0.6) }
        return Self.colors[index]
    }

    private func legend(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(name).font(.caption)
        }
    }

    private var hoverText: String? {
        guard let hovered, let day = report.timeline.first(where: { $0.date == hovered.day }) else { return nil }
        let cell = day.hours[hovered.hour].sorted { $0.value > $1.value }
        let when = day.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + " " + hourName(hovered.hour)
        guard !cell.isEmpty else { return when + " · nothing" }
        return when + " · " + cell.prefix(3).map { "\($0.key) \($0.value.compactTokens)" }.joined(separator: ", ")
    }
}

// MARK: - Branches

/// Git branches as units of work: what each feature cost.
private struct BranchesCard: View {
    let report: TokenReport
    let metric: TokenMetric
    @State private var showAll = false

    var body: some View {
        let branches = report.branches
        let shown = showAll ? branches : Array(branches.prefix(10))
        let top = shown.map { metric.value($0.counts) }.max() ?? 1
        let outside = report.lifetime.total - branches.reduce(0) { $0 + $1.counts.total }
        Card(title: "Branches", subtitle: "Cost per git branch, as a measure of what each feature cost",
             trailing: branches.isEmpty ? nil : "\(branches.count) branches") {
            if branches.isEmpty {
                Text("No git branches found for this work. Branches appear for sessions in a git repo.")
                    .font(.caption).foregroundStyle(Color("textSecondary"))
            } else {
                VStack(spacing: 10) {
                    ForEach(shown) { branch in
                        let value = metric.value(branch.counts)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(branch.branch).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                                Text(report.project == nil ? branch.project + (branch.repo.map { " / " + $0 } ?? "") : (branch.repo ?? ProjectUsage.topFolder))
                                    .font(.caption).foregroundStyle(Color("textSecondary")).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(dates(branch)).font(.caption).foregroundStyle(Color("textSecondary"))
                                Text("\(branch.sessions) session" + (branch.sessions == 1 ? "" : "s")).font(.caption).foregroundStyle(Color("textSecondary"))
                                    .frame(minWidth: 70, alignment: .trailing)
                                Text(value.compactTokens).font(.caption.monospacedDigit().bold()).frame(minWidth: 48, alignment: .trailing)
                                Text(branch.cost.dollars).font(.caption.monospacedDigit()).frame(minWidth: 56, alignment: .trailing)
                            }
                            GeometryReader { geometry in
                                Capsule().fill(Color("border").opacity(0.3)).overlay(alignment: .leading) {
                                    Capsule().fill(Color("violet")).frame(width: max(3, geometry.size.width * Double(value) / Double(max(top, 1))))
                                }
                            }.frame(height: 4)
                        }
                    }
                    HStack {
                        if branches.count > 10 {
                            Button(showAll ? "Show fewer" : "Show all \(branches.count)") { showAll.toggle() }.buttonStyle(.link).font(.caption)
                        }
                        Spacer()
                        if outside > 0 {
                            Text("\(outside.compactTokens) tokens were outside any repo").font(.caption).foregroundStyle(Color("textSecondary"))
                        }
                    }
                }
            }
        }
    }

    private func dates(_ branch: BranchUsage) -> String {
        let format = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let first = branch.first.formatted(format), last = branch.last.formatted(format)
        return first == last ? first : first + " – " + last
    }
}

// MARK: - Context bloat

/// Sessions that kept re-reading a huge context, and what that cost.
private struct BloatCard: View {
    let report: TokenReport
    var select: (SessionSummary) -> Void

    var body: some View {
        let since = report.calendar.date(byAdding: .day, value: -30, to: report.generated)!
        let bloat = report.bloatCost(since: since)
        let total = report.sessionList.filter { $0.end >= since }.reduce(0) { $0 + $1.cost }
        let sessions = report.bloatedSessions(since: since)
        let top = sessions.map(\.bloatCost).max() ?? 1
        let threshold = TokenReport.bloatThreshold.compactTokens
        Card(title: "Context bloat", subtitle: "Every turn re-reads the whole conversation. Past \(threshold) tokens, that adds up.") {
            VStack(alignment: .leading, spacing: 4) {
                Text(bloat.dollars + " of " + total.dollars).font(.system(size: 22, weight: .bold).monospacedDigit())
                Text("in the last 30 days went to re-reading context above \(threshold) tokens (\(total > 0 ? Int((bloat / total * 100).rounded()) : 0)% of the estimated cost). Starting a fresh session, or running /clear, when a task changes would have saved up to that much.")
                    .font(.caption).foregroundStyle(Color("textSecondary")).fixedSize(horizontal: false, vertical: true)
            }
            if !sessions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(sessions) { session in
                        Button { select(session) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(session.title).font(.caption.weight(.semibold)).lineLimit(1)
                                    Text(session.project).font(.caption).foregroundStyle(Color("textSecondary"))
                                    Spacer(minLength: 4)
                                    Text("peak \(session.peakContext.compactTokens) · \(session.bloatTurns) of \(session.points.count) turns over")
                                        .font(.caption).foregroundStyle(Color("textSecondary"))
                                    Text(session.bloatCost.dollars).font(.caption.monospacedDigit().bold()).frame(minWidth: 56, alignment: .trailing)
                                }
                                GeometryReader { geometry in
                                    Capsule().fill(Color("border").opacity(0.3)).overlay(alignment: .leading) {
                                        Capsule().fill(Color("violet")).frame(width: max(3, geometry.size.width * session.bloatCost / max(top, 0.01)))
                                    }
                                }.frame(height: 4)
                            }.padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Show this session's context over time")
                    }
                }
            }
        }
    }
}

// MARK: - Session history

private struct SessionsCard: View {
    let report: TokenReport
    var select: (SessionSummary) -> Void
    @State private var search = ""
    @State private var shown = 12

    var body: some View {
        let words = search.lowercased().split(separator: " ")
        let matches = report.sessionList.filter { session in
            let text = [session.title, session.project, session.repo ?? "", session.branch].joined(separator: " ").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        Card(title: "Sessions", subtitle: "Every Claude Code session, newest first. Click one for its context over time.",
             trailing: "\(matches.count) of \(report.sessionList.count)") {
            TextField("Search titles, projects and branches", text: $search).textFieldStyle(.roundedBorder)
            VStack(spacing: 0) {
                ForEach(matches.prefix(shown)) { session in
                    Button { select(session) } label: { SessionRow(session: session) }.buttonStyle(.plain)
                    Divider().opacity(0.5)
                }
            }
            if matches.count > shown {
                Button("Show more") { shown += 20 }.buttonStyle(.link).font(.caption)
            }
        }
    }
}

private struct SessionRow: View {
    let session: SessionSummary

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text(details).font(.caption).foregroundStyle(Color("textSecondary")).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(session.cost.dollars).font(.callout.monospacedDigit().bold())
                Text("\(session.counts.total.compactTokens) tokens · peak \(session.peakContext.compactTokens)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color("textSecondary"))
            }
        }
        .padding(.vertical, 8).contentShape(Rectangle())
    }

    private var details: String {
        var parts = [session.project + (session.repo.map { " / " + $0 } ?? "")]
        if !session.branch.isEmpty { parts.append(session.branch) }
        parts.append(session.start.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
        parts.append(duration(session.end.timeIntervalSince(session.start)))
        parts.append("\(session.points.count) turns")
        if session.compactions > 0 { parts.append("\(session.compactions) compaction" + (session.compactions == 1 ? "" : "s")) }
        return parts.joined(separator: " · ")
    }
}

private func duration(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds / 60)
    if minutes < 60 { return "\(max(minutes, 1))m" }
    let hours = minutes / 60
    return hours < 48 ? "\(hours)h \(minutes % 60)m" : "\(hours / 24)d \(hours % 24)h"
}

/// One session: its numbers and its context size over time, with the bloat line.
struct SessionDetailView: View {
    let session: SessionSummary
    var done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title).font(.title3.bold())
                Text(subtitle).font(.caption).foregroundStyle(Color("textSecondary"))
            }
            HStack(spacing: 10) {
                Tile(label: "Est. API cost", value: session.cost.dollars, detail: session.model)
                Tile(label: "Tokens", value: session.counts.total.compactTokens, detail: "\(session.messages.formatted()) messages")
                Tile(label: "Turns", value: session.points.count.formatted(), detail: "\(session.compactions) compaction" + (session.compactions == 1 ? "" : "s"))
                Tile(label: "Peak context", value: session.peakContext.compactTokens, detail: "\(session.bloatTurns) turns over \(TokenReport.bloatThreshold.compactTokens)")
                Tile(label: "Bloat cost", value: session.bloatCost.dollars, detail: "re-reading context over \(TokenReport.bloatThreshold.compactTokens)")
            }.fixedSize(horizontal: false, vertical: true)
            Text("Context per turn").font(.system(size: 13, weight: .bold))
            Chart {
                ForEach(Array(session.points.enumerated()), id: \.offset) { index, point in
                    LineMark(x: .value("Turn", index + 1), y: .value("Context", point.context))
                        .foregroundStyle(Color("violet"))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                RuleMark(y: .value("Threshold", TokenReport.bloatThreshold))
                    .foregroundStyle(Color("textSecondary"))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .leading) {
                        Text("Bloat line, \(TokenReport.bloatThreshold.compactTokens)").font(.caption2).foregroundStyle(Color("textSecondary"))
                    }
            }
            .chartXAxisLabel("Turn")
            .chartYAxis { AxisMarks { value in
                AxisGridLine().foregroundStyle(Color("border").opacity(0.4))
                AxisValueLabel { if let number = value.as(Double.self) { Text(number.compactTokens) } }
            } }
            .frame(height: 240)
            Text("Each turn re-reads everything above the line. A drop is a compaction or /clear. Starting fresh when the task changes keeps every later turn cheap.")
                .font(.caption).foregroundStyle(Color("textSecondary")).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 760)
        .foregroundStyle(Color("text"))
        .background(Color("background"))
    }

    private var subtitle: String {
        var parts = [session.project + (session.repo.map { " / " + $0 } ?? "")]
        if !session.branch.isEmpty { parts.append(session.branch) }
        parts.append(session.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
        parts.append(duration(session.end.timeIntervalSince(session.start)))
        return parts.joined(separator: " · ")
    }
}
