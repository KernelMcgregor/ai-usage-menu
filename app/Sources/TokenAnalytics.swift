import Foundation

/// Which tokens a chart counts. Cache reads are usually most of the total (the whole conversation is
/// re-read on every turn), so the other views show the work that was new on each request.
enum TokenMetric: String, CaseIterable, Identifiable, Sendable {
    case all = "All tokens"
    case fresh = "Without cache reads"
    case output = "Output only"

    var id: String { rawValue }

    func value(_ counts: TokenCounts) -> Int {
        switch self {
        case .all: return counts.total
        case .fresh: return counts.fresh
        case .output: return counts.output
        }
    }
}

struct DayTotal: Identifiable, Equatable, Sendable {
    /// Local midnight.
    let date: Date
    var counts: TokenCounts
    var cost: Double
    var messages: Int
    var id: Date { date }
}

/// A model or a project with its totals.
struct RankedUsage: Identifiable, Equatable, Sendable {
    let name: String
    var counts: TokenCounts
    var cost: Double
    var messages: Int
    var id: String { name }
}

/// A project with its total and its repos.
struct ProjectUsage: Identifiable, Equatable, Sendable {
    let name: String
    var counts: TokenCounts
    var cost: Double
    var messages: Int
    /// Repos inside the project; work in the project's own top folder is listed as `topFolder`.
    var repos: [RankedUsage]
    var id: String { name }

    static let topFolder = "Top folder"
}

/// A git branch in a repo, as a unit of work.
struct BranchUsage: Identifiable, Equatable, Sendable {
    let project: String
    let repo: String?
    let branch: String
    var counts: TokenCounts
    var cost: Double
    var messages: Int
    var sessions: Int
    var first: Date
    var last: Date
    var id: String { project + "|" + (repo ?? "") + "|" + branch }
}

/// One Claude Code session, with what its context cost.
struct SessionSummary: Identifiable, Sendable {
    let id: String
    let title: String
    let project: String
    let repo: String?
    let branch: String
    let model: String
    let start: Date
    let end: Date
    let counts: TokenCounts
    let cost: Double
    let messages: Int
    let compactions: Int
    let points: [ContextPoint]
    let peakContext: Int
    /// Requests whose context was over TokenReport.bloatThreshold.
    let bloatTurns: Int
    /// Context re-read above the threshold, summed over those requests.
    let bloatTokens: Int
    /// What re-reading that context cost: roughly what starting fresh at the threshold would have saved, at most.
    let bloatCost: Double
}

/// One day of the focus timeline: tokens per hour for each project (or repo, within one project).
struct TimelineDay: Identifiable, Sendable {
    let date: Date
    var hours: [[String: Int]]
    var id: Date { date }
}

/// Everything the analytics window shows, computed from the ledger. Pure, so it is unit-tested.
struct TokenReport: Sendable {
    /// Context above this many tokens counts as bloat: every request re-reads it.
    static let bloatThreshold = 150_000
    static let timelineDays = 14

    let generated: Date
    let calendar: Calendar
    let grouping: ProjectGrouping
    /// The project the report is limited to, or nil for everything.
    let project: String?
    /// The first day with any tokens, or nil before the first Claude Code message.
    let firstDay: Date?
    /// One entry per local day from firstDay through today, including days with no tokens.
    let days: [DayTotal]
    /// [weekday 0 (Sunday) ... 6][hour 0...23], in local time.
    let grid: [[TokenCounts]]
    let models: [RankedUsage]
    let projects: [ProjectUsage]
    let branches: [BranchUsage]
    /// Newest first.
    let sessionList: [SessionSummary]
    /// The last `timelineDays` days, oldest first, in all-token counts.
    let timeline: [TimelineDay]
    /// Timeline categories, biggest first: projects, or a project's repos when the report is limited to one.
    let timelineCategories: [String]
    let sessions: [String: SessionTotal]
    /// Models that have no price in ModelPricing, so they are left out of cost estimates.
    let unpricedModels: [String]
    let busiestHour: (date: Date, counts: TokenCounts)?

    let today: TokenCounts
    let yesterday: TokenCounts
    let thisWeek: TokenCounts
    /// Last week up to the same point in the week as now, for a fair comparison.
    let lastWeekToDate: TokenCounts
    let thisMonth: TokenCounts
    let lastMonthToDate: TokenCounts
    let lifetime: TokenCounts
    let costToday: Double
    let costWeek: Double
    let costMonth: Double
    let costLifetime: Double
    let messages: Int

    let currentStreak: Int
    let longestStreak: Int
    let activeDays: Int

    init(snapshot: LedgerSnapshot, grouping: ProjectGrouping = ProjectGrouping(), project: String? = nil,
         now: Date = Date(), calendar: Calendar = .current) {
        generated = now
        self.calendar = calendar
        self.grouping = grouping
        self.project = project
        var places: [String: ProjectGrouping.Place] = [:]
        func place(_ folder: String) -> ProjectGrouping.Place {
            if let known = places[folder] { return known }
            let found = grouping.place(folder)
            places[folder] = found
            return found
        }
        let included = project == nil ? snapshot.buckets : snapshot.buckets.filter { place($0.folder).project == project }
        sessions = project == nil ? snapshot.sessions : snapshot.sessions.filter { place($0.value.folder).project == project }
        let todayStart = calendar.startOfDay(for: now)
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? todayStart
        let monthStart = calendar.dateInterval(of: .month, for: now)?.start ?? todayStart
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart)!
        let lastWeekStart = calendar.date(byAdding: .weekOfYear, value: -1, to: weekStart)!
        let lastWeekPoint = calendar.date(byAdding: .weekOfYear, value: -1, to: now)!
        let lastMonthStart = calendar.date(byAdding: .month, value: -1, to: monthStart)!
        let lastMonthPoint = calendar.date(byAdding: .month, value: -1, to: now)!

        var byDay: [Date: DayTotal] = [:]
        var grid = Array(repeating: Array(repeating: TokenCounts.zero, count: 24), count: 7)
        var models: [String: RankedUsage] = [:]
        var projects: [String: ProjectUsage] = [:]
        var repos: [String: [String: RankedUsage]] = [:]
        var branchTotals: [String: BranchUsage] = [:]
        let timelineStart = calendar.date(byAdding: .day, value: -(Self.timelineDays - 1), to: todayStart)!
        var timeline = (0..<Self.timelineDays).map { offset in
            TimelineDay(date: calendar.date(byAdding: .day, value: offset, to: timelineStart)!, hours: Array(repeating: [:], count: 24))
        }
        var categoryTotals: [String: Int] = [:]
        var unpriced = Set<String>()
        var byHour: [Int: TokenCounts] = [:]
        var today = TokenCounts.zero, yesterday = TokenCounts.zero, thisWeek = TokenCounts.zero, lastWeek = TokenCounts.zero
        var thisMonth = TokenCounts.zero, lastMonth = TokenCounts.zero, lifetime = TokenCounts.zero
        var costToday = 0.0, costWeek = 0.0, costMonth = 0.0, costLifetime = 0.0
        var messages = 0

        for bucket in included {
            let date = bucket.date
            let counts = bucket.counts
            let pricing = ModelPricing.forModel(bucket.model)
            if pricing == nil { unpriced.insert(bucket.model) }
            let cost = pricing?.cost(counts) ?? 0
            let day = calendar.startOfDay(for: date)
            byDay[day, default: DayTotal(date: day, counts: .zero, cost: 0, messages: 0)].counts += counts
            byDay[day]!.cost += cost
            byDay[day]!.messages += bucket.messages
            let parts = calendar.dateComponents([.weekday, .hour], from: date)
            grid[(parts.weekday ?? 1) - 1][parts.hour ?? 0] += counts
            models[bucket.model, default: RankedUsage(name: bucket.model, counts: .zero, cost: 0, messages: 0)].counts += counts
            models[bucket.model]!.cost += cost
            models[bucket.model]!.messages += bucket.messages
            let spot = place(bucket.folder)
            projects[spot.project, default: ProjectUsage(name: spot.project, counts: .zero, cost: 0, messages: 0, repos: [])].counts += counts
            projects[spot.project]!.cost += cost
            projects[spot.project]!.messages += bucket.messages
            let repo = spot.repo ?? ProjectUsage.topFolder
            repos[spot.project, default: [:]][repo, default: RankedUsage(name: repo, counts: .zero, cost: 0, messages: 0)].counts += counts
            repos[spot.project]![repo]!.cost += cost
            repos[spot.project]![repo]!.messages += bucket.messages
            byHour[bucket.hour, default: .zero] += counts
            if !bucket.branch.isEmpty {
                let branch = BranchUsage(project: spot.project, repo: spot.repo, branch: bucket.branch, counts: .zero, cost: 0,
                                         messages: 0, sessions: 0, first: date, last: date)
                var total = branchTotals[branch.id] ?? branch
                total.counts += counts
                total.cost += cost
                total.messages += bucket.messages
                total.first = min(total.first, date)
                total.last = max(total.last, date)
                branchTotals[branch.id] = total
            }
            if date >= timelineStart, let index = calendar.dateComponents([.day], from: timelineStart, to: day).day, index < Self.timelineDays {
                let category = project == nil ? spot.project : (spot.repo ?? ProjectUsage.topFolder)
                timeline[index].hours[calendar.component(.hour, from: date)][category, default: 0] += counts.total
                categoryTotals[category, default: 0] += counts.total
            }

            lifetime += counts; costLifetime += cost; messages += bucket.messages
            if date >= todayStart { today += counts; costToday += cost }
            if date >= yesterdayStart && date < todayStart { yesterday += counts }
            if date >= weekStart { thisWeek += counts; costWeek += cost }
            if date >= lastWeekStart && date < lastWeekPoint { lastWeek += counts }
            if date >= monthStart { thisMonth += counts; costMonth += cost }
            if date >= lastMonthStart && date < lastMonthPoint { lastMonth += counts }
        }

        let first = byDay.keys.min()
        var days: [DayTotal] = []
        if let first {
            var day = first
            while day <= todayStart {
                days.append(byDay[day] ?? DayTotal(date: day, counts: .zero, cost: 0, messages: 0))
                day = calendar.date(byAdding: .day, value: 1, to: day)!
            }
        }
        firstDay = first
        self.days = days
        self.grid = grid
        self.models = models.values.sorted { $0.counts.total > $1.counts.total }
        self.projects = projects.values.map { project in
            var project = project
            project.repos = (repos[project.name] ?? [:]).values.sorted { $0.counts.total > $1.counts.total }
            return project
        }.sorted { $0.counts.total > $1.counts.total }
        unpricedModels = unpriced.sorted()
        self.timeline = timeline
        timelineCategories = categoryTotals.sorted { $0.value > $1.value }.map(\.key)
        let summaries = sessions.map { id, session -> SessionSummary in
            let spot = place(session.folder)
            let pricing = ModelPricing.forModel(session.model)
            let over = session.points.map { max(0, $0.context - Self.bloatThreshold) }
            let bloat = over.reduce(0, +)
            return SessionSummary(id: id, title: session.title ?? "Untitled session", project: spot.project, repo: spot.repo,
                                  branch: session.branch, model: session.model, start: session.start, end: session.end,
                                  counts: session.counts, cost: pricing?.cost(session.counts) ?? 0, messages: session.messages,
                                  compactions: session.compactions.count, points: session.points,
                                  peakContext: session.points.map(\.context).max() ?? 0, bloatTurns: over.filter { $0 > 0 }.count,
                                  bloatTokens: bloat, bloatCost: Double(bloat) * (pricing?.cacheRead ?? 0) / 1_000_000)
        }
        sessionList = summaries.sorted { $0.start > $1.start }
        var sessionCounts: [String: Int] = [:]
        for session in sessions.values {
            let worked = Set(session.branchTokens.keys.compactMap { key -> String? in
                let parts = key.split(separator: "\n", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return nil }
                let spot = place(parts[0])
                return spot.project + "|" + (spot.repo ?? "") + "|" + parts[1]
            })
            for id in worked { sessionCounts[id, default: 0] += 1 }
        }
        branches = branchTotals.values.map { branch in
            var branch = branch
            branch.sessions = sessionCounts[branch.id] ?? 0
            return branch
        }.sorted { $0.cost > $1.cost }
        busiestHour = byHour.max { $0.value.total < $1.value.total }.map { (Date(timeIntervalSince1970: Double($0.key) * 3600), $0.value) }
        self.today = today; self.yesterday = yesterday; self.thisWeek = thisWeek; self.lastWeekToDate = lastWeek
        self.thisMonth = thisMonth; self.lastMonthToDate = lastMonth; self.lifetime = lifetime
        self.costToday = costToday; self.costWeek = costWeek; self.costMonth = costMonth; self.costLifetime = costLifetime
        self.messages = messages

        let active = days.map { !$0.counts.isEmpty }
        activeDays = active.filter { $0 }.count
        var longest = 0, run = 0
        for isActive in active {
            run = isActive ? run + 1 : 0
            longest = max(longest, run)
        }
        longestStreak = longest
        // Today without tokens yet doesn't break the streak; it just hasn't been extended.
        var current = 0
        for (index, isActive) in active.enumerated().reversed() {
            if isActive { current += 1 }
            else if index == active.count - 1 { continue }
            else { break }
        }
        currentStreak = current
    }

    // MARK: Views of the data by metric

    /// Sessions since `date` whose context bloat cost the most.
    func bloatedSessions(since date: Date, limit: Int = 6) -> [SessionSummary] {
        Array(sessionList.filter { $0.end >= date && $0.bloatCost > 0 }.sorted { $0.bloatCost > $1.bloatCost }.prefix(limit))
    }

    /// A session active in the last 15 minutes whose latest turn re-read at least 300K tokens.
    func liveBloat(minimum: Int = 300_000) -> SessionSummary? {
        sessionList.first { generated.timeIntervalSince($0.end) < 15 * 60 && ($0.points.last?.context ?? 0) >= minimum }
    }

    /// The bloat cost of every session active since `date`.
    func bloatCost(since date: Date) -> Double {
        sessionList.filter { $0.end >= date }.reduce(0) { $0 + $1.bloatCost }
    }

    func biggestDay(_ metric: TokenMetric) -> DayTotal? {
        days.max { metric.value($0.counts) < metric.value($1.counts) }.flatMap { metric.value($0.counts) > 0 ? $0 : nil }
    }

    var biggestSession: (id: String, session: SessionTotal)? {
        sessions.max { $0.value.counts.total < $1.value.counts.total }.map { ($0.key, $0.value) }
    }

    /// Average tokens in each local hour of the day, per day since the first day.
    func hourOfDay(_ metric: TokenMetric) -> [Double] {
        let span = Double(max(days.count, 1))
        return (0..<24).map { hour in Double(grid.reduce(0) { $0 + metric.value($1[hour]) }) / span }
    }

    /// Average tokens on each weekday (0 = Sunday), per occurrence of that weekday since the first day.
    func weekdayAverages(_ metric: TokenMetric) -> [Double] {
        var occurrences = Array(repeating: 0, count: 7)
        for day in days { occurrences[calendar.component(.weekday, from: day.date) - 1] += 1 }
        return (0..<7).map { weekday in
            let total = grid[weekday].reduce(0) { $0 + metric.value($1) }
            return occurrences[weekday] == 0 ? 0 : Double(total) / Double(occurrences[weekday])
        }
    }

    func peakHour(_ metric: TokenMetric) -> Int? {
        let hours = hourOfDay(metric)
        guard let top = hours.max(), top > 0 else { return nil }
        return hours.firstIndex(of: top)
    }

    func peakWeekday(_ metric: TokenMetric) -> Int? {
        let averages = weekdayAverages(metric)
        guard let top = averages.max(), top > 0 else { return nil }
        return averages.firstIndex(of: top)
    }

    /// Average per day over the last `count` days including today.
    func dailyAverage(_ metric: TokenMetric, lastDays count: Int) -> Double {
        let recent = days.suffix(count)
        guard !recent.isEmpty else { return 0 }
        return Double(recent.reduce(0) { $0 + metric.value($1.counts) }) / Double(recent.count)
    }

    /// This month's estimated cost projected to the end of the month at this month's daily pace.
    var projectedMonthCost: Double {
        guard let range = calendar.range(of: .day, in: .month, for: generated) else { return costMonth }
        let elapsed = Double(calendar.component(.day, from: generated) - 1) + generated.timeIntervalSince(calendar.startOfDay(for: generated)) / 86_400
        return elapsed <= 0 ? costMonth : costMonth / elapsed * Double(range.count)
    }

    /// Trailing average over `window` days ending at each day.
    static func movingAverage(_ values: [Int], window: Int) -> [Double] {
        var result: [Double] = []
        var sum = 0
        for index in values.indices {
            sum += values[index]
            if index >= window { sum -= values[index - window] }
            result.append(Double(sum) / Double(min(index + 1, window)))
        }
        return result
    }
}

extension Int {
    /// 1.2K, 3.4M, 7.7B.
    var compactTokens: String { Double(self).compactTokens }
}

extension Double {
    var compactTokens: String {
        let value = abs(self)
        let sign = self < 0 ? "-" : ""
        switch value {
        case 1e9...: return sign + Self.trim(value / 1e9) + "B"
        case 1e6...: return sign + Self.trim(value / 1e6) + "M"
        case 1e3...: return sign + Self.trim(value / 1e3) + "K"
        default: return sign + String(Int(value.rounded()))
        }
    }

    private static func trim(_ value: Double) -> String {
        value >= 100 ? String(Int(value.rounded())) : String(format: "%.1f", value).replacingOccurrences(of: ".0", with: "")
    }

    /// $1,234 or $12.34 for small amounts.
    var dollars: String {
        self >= 100 ? "$" + Int(self.rounded()).formatted() : String(format: "$%.2f", self)
    }
}
