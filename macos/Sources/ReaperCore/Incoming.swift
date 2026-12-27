import Foundation

/// How many emails arrive a day, and how many of them stay in the INBOX.
public struct IncomingRate: Sendable {
    public struct Day: Identifiable, Sendable {
        public var date: Date
        public var arrived = 0
        /// Not deleted so far.
        public var stayed = 0
        /// What would have stayed had your decisions been carried out.
        public var decided = 0
        /// Means of this day and the six before it.
        public var arrivedAverage = 0.0
        public var stayedAverage = 0.0
        public var decidedAverage = 0.0
        public var id: Date { date }
    }

    /// Whole days only, oldest first: today would read low until it's over.
    public var days: [Day] = []
    /// The day the app first unsubscribed you from something.
    public var began: Date?
    /// Emails arriving a day in the 30 days before that, and since (up to 30
    /// days). The second waits for a week of data.
    public var before: Double?
    public var since: Double?
    /// Set while older emails are still being scanned: the graph starts here.
    public var from: Date?
    /// Days of it worth drawing.
    static let enough = 14

    public static let window = 7

    static func build(_ emails: [(date: Date, stayed: Bool, waiting: Bool)], began: Date?, from: Date? = nil, now: Date = Date(), calendar: Calendar = .current) -> IncomingRate {
        let today = calendar.startOfDay(for: now)
        // Dates come from the senders: some are nonsense
        var earliest = calendar.date(byAdding: .year, value: -20, to: today)!
        // Its first day is only partly scanned
        let start = from.map { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0))! }
        if let start { earliest = max(earliest, start - 1) }
        var counts: [Date: (arrived: Int, stayed: Int, decided: Int)] = [:]
        for e in emails where e.date < today && e.date > earliest {
            let day = calendar.startOfDay(for: e.date)
            counts[day, default: (0, 0, 0)].arrived += 1
            if e.stayed { counts[day]!.stayed += 1 }
            if e.stayed, !e.waiting { counts[day]!.decided += 1 }
        }
        var rate = IncomingRate(began: began.map(calendar.startOfDay))
        guard var day = start ?? counts.keys.min(), day < today else { return rate }
        while day < today {
            let c = counts[day] ?? (0, 0, 0)
            rate.days.append(Day(date: day, arrived: c.arrived, stayed: c.stayed, decided: c.decided))
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        for i in rate.days.indices where i >= window - 1 {
            let last = rate.days[(i - window + 1)...i]
            rate.days[i].arrivedAverage = Double(last.reduce(0) { $0 + $1.arrived }) / Double(window)
            rate.days[i].decidedAverage = Double(last.reduce(0) { $0 + $1.decided }) / Double(window)
            rate.days[i].stayedAverage = Double(last.reduce(0) { $0 + $1.stayed }) / Double(window)
        }
        rate.days.removeFirst(min(window - 1, rate.days.count))
        if let start = rate.began {
            func mean(_ d: ArraySlice<Day>) -> Double { Double(d.reduce(0) { $0 + $1.arrived }) / Double(d.count) }
            let earlier = rate.days.filter { $0.date < start }.suffix(30)
            let later = rate.days.filter { $0.date > start }.suffix(30)
            if earlier.count == 30 { rate.before = mean(earlier) }
            if later.count >= window { rate.since = mean(later) }
        }
        return rate
    }
}

extension ReviewService {
    /// Changes when the rate below would.
    public var incomingVersion: [Int] { [scanned, items.count, inFlight.count, board.waiting.count, unsubscribed.count] }

    /// From every scanned email. One counts as staying until it's deleted, even
    /// if your decisions cover it.
    /// While the INBOX is still being scanned it covers what's done, newest mail
    /// first; nil until that's a couple of weeks.
    public func incomingRate() async -> IncomingRate? {
        let whole = unscanned == 0
        let frontier = frontier
        guard whole || frontier != nil else { return nil }
        let staying = Set(items.keys).subtracting(inFlight)
        let waiting = Set(board.waiting.map(\.id)).subtracting(book.returned ?? [])
        let reports = pages.map { files.batch($0.id).appending(path: "report.jsonl") }
        let ids = pages.map(\.id)
        let began = unsubscribed.values.filter(\.succeeded).map(\.at).min()
        return await Task.detached {
            var seen: Set<String> = []
            var from: Date?
            if !whole, let frontier, let i = ids.firstIndex(of: frontier.id) {
                // The middle date of its oldest few: a sender's clock can be years off
                let oldest = JSON.lines(ReportRow.self, at: reports[i]).sorted { (Int($0.uid) ?? 0) < (Int($1.uid) ?? 0) }.prefix(21).map(\.date).sorted()
                guard !oldest.isEmpty else { return nil }
                from = oldest[oldest.count / 2]
            }
            let emails = reports.flatMap { JSON.lines(ReportRow.self, at: $0) }.filter { seen.insert($0.uid).inserted }
                .map { (date: $0.date, stayed: staying.contains($0.uid), waiting: waiting.contains($0.uid)) }
            var rate = IncomingRate.build(emails, began: began, from: from)
            rate.from = from
            return whole || rate.days.count >= IncomingRate.enough - IncomingRate.window + 1 ? rate : nil
        }.value
    }
}
