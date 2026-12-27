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

    public static let window = 7

    static func build(_ emails: [(date: Date, stayed: Bool, waiting: Bool)], began: Date?, now: Date = Date(), calendar: Calendar = .current) -> IncomingRate {
        let today = calendar.startOfDay(for: now)
        // Dates come from the senders: some are nonsense
        let earliest = calendar.date(byAdding: .year, value: -20, to: today)!
        var counts: [Date: (arrived: Int, stayed: Int, decided: Int)] = [:]
        for e in emails where e.date < today && e.date > earliest {
            let day = calendar.startOfDay(for: e.date)
            counts[day, default: (0, 0, 0)].arrived += 1
            if e.stayed { counts[day]!.stayed += 1 }
            if e.stayed, !e.waiting { counts[day]!.decided += 1 }
        }
        var rate = IncomingRate(began: began.map(calendar.startOfDay))
        guard var day = counts.keys.min() else { return rate }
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
    public var incomingVersion: [Int] {
        [scanned, items.count, inFlight.count, board.waiting.count, unsubscribed.count, storage?.dates.count ?? 0]
    }

    /// From the arrival date of every email in the INBOX, so it needs no scan,
    /// plus the scanned ones that have left it. One counts as staying until it's
    /// deleted, even if your decisions cover it. Nil until the dates are known,
    /// unless everything has been scanned.
    public func incomingRate() async -> IncomingRate? {
        let dates = storage?.dates ?? [:]
        guard !dates.isEmpty || unscanned == 0 else { return nil }
        let here = Set(items.keys).subtracting(inFlight)
        let waiting = Set(board.waiting.map(\.id)).subtracting(book.returned ?? [])
        // A running page writes its report before its emails are in `items`:
        // missing there, they'd look deleted. The server's dates cover them.
        let reports = pages.filter { $0.status != .dryRun }.map { (url: files.batch($0.id).appending(path: "report.jsonl"), began: $0.createdAt) }
        // Until everything is scanned, later mail is only partly known
        let now = unscanned == 0 ? Date() : storage?.asked ?? Date()
        let began = unsubscribed.values.filter(\.succeeded).map(\.at).min()
        return await Task.detached {
            var emails: [(date: Date, stayed: Bool, waiting: Bool)] = []
            var seen: Set<String> = []
            for report in reports {
                for row in JSON.lines(ReportRow.self, at: report.url) where seen.insert(row.uid).inserted {
                    // Dated after its scan began: a stand-in for a date that couldn't be read
                    guard let date = dates[row.uid] ?? (row.date < report.began ? row.date : nil) else { continue }
                    emails.append((date, here.contains(row.uid), waiting.contains(row.uid)))
                }
            }
            for (uid, date) in dates where !seen.contains(uid) { emails.append((date, true, false)) }
            return IncomingRate.build(emails, began: began, now: now)
        }.value
    }
}
