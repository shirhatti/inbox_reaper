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
    /// Every email the app has moved to this account's Trash, less those put back.
    public var trashed: Int {
        state.batches.reduce(0) { $0 + $1.deleted }
            + book.actions.reduce(0) { $0 + $1.moved.count { $0.folder != nil } }  // archived ones have no page
    }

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
        return (board.notices + board.stopped.filter { $0.tier == .low }).filter {
            !deservesALook($0) && book.returned?.contains($0.id) != true && seen.insert($0.id).inserted
        }
    }

    /// Checking tens of thousands takes seconds, and Home asks at every change.
    private func deservesALook(_ item: ReviewItem) -> Bool {
        if let known = looks[item.id] { return known }
        let look = item.deservesALook
        looks[item.id] = look
        return look
    }

    /// Emails in each part of the clutter, which can be undone on its own.
    static let clutterPart = 500

    /// Deletes the old clutter there is now, a part at a time. Unsubscribes from nothing.
    public func clearClutter() throws {
        stopClearing()
        clearingTrashed = trashed
        clearingFailures = 0
        clearing = clutter.map(\.id)
        try clearMore(wait: true)
    }

    /// The part being moved is finished; the rest stays.
    public func stopClearing() {
        clearing = []
        clearingTried = []
        clearingPause?.cancel()
    }

    /// Only the first part waits, as you've had the time to change your mind.
    func clearMore(wait: Bool = false) throws {
        while !clearing.isEmpty {
            let part = Set(clearing.prefix(Self.clutterPart))
            clearing.removeFirst(min(Self.clutterPart, clearing.count))
            // Decided or gone meanwhile: no longer clutter
            let items = clutter.filter { part.contains($0.id) }
            if items.isEmpty { continue }
            clearingTried.formUnion(part)
            return try decideOld("Old clutter", items, items, part, wait: wait)
        }
    }

    /// The next part, or after trouble with the mail server, a while later. What
    /// failed goes last. Gives up once nothing has moved ten times in a row.
    func clearAfter(_ moved: Bool) {
        if moved, clearing.isEmpty { return }
        if !moved {
            let left = clutter.map(\.id).filter(clearingTried.contains)
            clearingTried.subtract(left)
            clearing += left
        }
        guard !clearing.isEmpty else { return }
        let progress = moved || trashed > clearingTrashed
        clearingTrashed = trashed
        clearingFailures = progress ? 0 : clearingFailures + 1
        guard !moved else { return attemptClearing() }
        guard clearingFailures < 10 else { return stopClearing() }
        clearingPause?.cancel()
        let delay = (progress ? retryDelays.first : retryDelays.last) ?? .seconds(900)
        clearingPause = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            attemptClearing()
        }
    }

    private func attemptClearing() {
        do { try clearMore() } catch { stopClearing() }
    }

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
        await mendDates(box)
        refresh()
        await listArchive(box)
    }

    /// Emails whose own date can't be read were once recorded as sent when they
    /// were scanned. Gives those, and any dated after they arrived, the arrival date.
    private func mendDates(_ box: Mailbox) async {
        var wrong: [Int: [String: Date]] = [:]
        for i in items.values {
            if let arrived = storage?.dates[i.id], MailDate.isTooLate(i.row.date, arrived: arrived) { wrong[i.page, default: [:]][i.id] = arrived }
        }
        guard !wrong.isEmpty, let validity = try? await box.inbox().validity else { return }
        for (page, dates) in wrong where batch(page)?.uidvalidity == validity {
            try? editLines(page, "report.jsonl") { row in
                var row = row
                if let d = dates[row.uid] { row.date = d }
                return row
            }
            load(page)
            await Task.yield()
        }
    }
}
