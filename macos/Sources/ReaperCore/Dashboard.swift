import Foundation

/// What emails take up, from the mail server.
public struct Storage: Sendable {
    /// Bytes of each INBOX email by UID.
    var sizes: [String: Int]
    /// When the server got each, by UID.
    var dates: [String: Date] = [:]
    /// When the server was asked.
    var asked = Date()
    /// Big archived emails, once listed.
    var archive: Archive?
    /// Why archived emails aren't listed yet, or at all.
    public var archiveNote: String?
    /// The whole account's, if the server says.
    public var used: Int?
    public var limit: Int?
    public var inbox: Int { sizes.values.reduce(0, +) }
}

/// The few things worth doing next, for the landing page.
public struct Dashboard: Sendable {
    /// Emails your decisions cover, and how many of them arrived a day lately.
    public var waiting = 0
    public var waitingPerDay = 0.0
    /// The undecided senders that send most, up to ten.
    public var loudest: [String] = []
    public var loudestPerDay = 0.0
    /// Old notices, and suggestions from senders that stopped which look safe.
    public var clutter: [ReviewItem] = []

    /// Fewer than this from all of them together isn't worth your time.
    public static let worthDeciding = 0.5
    public var loudestMatter: Bool { !loudest.isEmpty && loudestPerDay >= Self.worthDeciding }
}

extension ReviewService {
    public var dashboard: Dashboard {
        var d = Dashboard()
        let month = Date() - 30 * 86400
        let waiting = board.waiting.filter { book.returned?.contains($0.id) != true }
        d.waiting = waiting.count
        d.waitingPerDay = Double(waiting.count { $0.row.date > month }) / 30
        let loudest = board.senders.filter { !$0.stopped && $0.suggested.count > 1 }.prefix(10)
        d.loudest = loudest.map(\.address)
        d.loudestPerDay = loudest.reduce(0) { $0 + $1.perMonth } / 30
        d.clutter = clutter
        return d
    }

    private var clutter: [ReviewItem] {
        var seen: Set<String> = []
        // The same rule as the ticks on the Senders page
        return (board.notices + board.stopped.filter { $0.tier == .low }).filter { seen.insert($0.id).inserted }
    }

    /// Deletes the old clutter in one go. Unsubscribes from nothing.
    public func clearClutter() throws { try decideOld("Old clutter", clutter, clutter, Set(clutter.map(\.id))) }

    /// Deletes the big emails you picked. The others stay on offer.
    public func deleteBiggest(_ picked: Set<String>) throws {
        let chosen = board.biggest.filter { picked.contains($0.id) }
        try decideOld("Biggest emails", chosen, chosen, picked)
    }

    // MARK: storage

    public func size(_ items: [ReviewItem]) -> Int { items.reduce(0) { $0 + (size($1) ?? 0) } }
    public func size(_ item: ReviewItem) -> Int? { item.isArchived ? storage?.archive?.sizes[item.id] : storage?.sizes[item.id] }

    /// Asks the server for sizes and dates once. Reads no email.
    public func loadStorage() async {
        guard storage == nil, !loadingStorage else { return }
        loadingStorage = true
        defer { loadingStorage = false }
        guard let box = try? connect() else { return }
        defer { Task { await box.close() } }
        guard let all = try? await box.overview(), !all.sizes.isEmpty else { return }
        storage = Storage(sizes: all.sizes, dates: all.dates)  // enough for the graph
        if let quota = try? await box.quota() {
            storage?.used = quota.used
            storage?.limit = quota.limit
        }
        refresh()
        await loadArchive(box)
    }
}
