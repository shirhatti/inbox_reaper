import Foundation

/// What to do with one sender's emails, now and in later scans.
public enum Choice: String, Codable, Sendable {
    case suggested, everything, keep
}

/// One thing you decided, with enough to undo it.
public struct SenderAction: Codable, Sendable, Identifiable {
    public struct Moved: Codable, Sendable {
        var uid: String
        var page: Int
        var trash: String?  // its UID in the Trash folder
        var folder: String?  // where it was, unless the INBOX
    }

    public var id: Int
    public var date = Date()
    /// Nil when it covers several senders.
    public var address: String?
    public var name: String
    public var choice: Choice
    var replaced: Choice?  // the sender's earlier decision
    var pages: [Int] = []  // pages in review at the time
    var spared: [String] = []  // suggested emails you chose to keep
    /// Emails you chose that weren't suggested, so a failed move isn't the end of them.
    var picked: [String]?
    /// Emails the last look before a delete refused to move.
    public var held: [String] = []
    public var moved: [Moved] = []
    var trashValidity: String?
    public var undone = false
    /// Old or big emails rather than a sender: nothing is unsubscribed.
    var notices: Bool?
    public var error: String?
}

/// `senders.json`: your decisions, and what was done about them.
struct SenderBook: Codable, Sendable {
    var version = 1
    var decisions: [String: Choice] = [:]
    var actions: [SenderAction] = []
    /// True once an undo has been seen to put emails back in this account's INBOX.
    var undoWorks = false
    /// Emails an undo brought back, which only you delete again. Optional: older files lack it.
    var returned: Set<String>?
}

public struct SenderGroup: Identifiable, Sendable {
    public var address: String
    public var name: String
    /// Newest first.
    public var items: [ReviewItem]
    public var suggested: Set<String> = []
    /// Emails a month lately: each counts half as much for every 30 days of age.
    public var perMonth = 0.0
    /// How much future mail deciding is likely to stop. Suggested emails count in
    /// full; the rest a quarter, as you may well keep them.
    var impact = 0.0
    /// Nothing for over a year, so deciding changes nothing about what arrives.
    public var stopped = false
    /// Notifications or ads throughout, so nearly all of them are suggested.
    public var isBulk = false
    public var id: String { address }
}

/// What's left to decide, worked out from the scans and your decisions.
public struct SenderBoard: Sendable {
    /// Undecided senders, those whose decision stops the most future mail first.
    public var senders: [SenderGroup] = []
    /// Suggested emails from senders that stopped emailing you over a year ago.
    public var stopped: [ReviewItem] = []
    /// Senders that stopped but left many emails, those with most first. What's
    /// suggested here goes by the sender as a whole, not email by email.
    public var old: [SenderGroup] = []
    /// The suggested email of each sender still active that has just one.
    public var oneOffs: [ReviewItem] = []
    /// Delivery updates, statement notices and calendar reminders over 30 days old.
    public var notices: [ReviewItem] = []
    /// The biggest emails you could delete, once their sizes are known.
    public var biggest: [ReviewItem] = []
    /// Emails your earlier decisions cover that haven't been moved yet.
    public var waiting: [ReviewItem] = []
    /// Suggested emails from senders still active.
    public var suggestions = 0
}

enum MoveOp {
    case move(Int, [String], due: Date)
    case restore(Int)
}

/// Decisions about senders, and the only code that moves emails.
///
/// An email goes to Trash only because you chose it or its sender, and only
/// after a last check that it's still the same email and no hard keep applies.
extension ReviewService {
    public var actions: [SenderAction] { book.actions }
    public var undoWorks: Bool { book.undoWorks }
    public var scanned: Int { pages.filter { $0.status != .dryRun }.reduce(0) { $0 + $1.size } }

    // MARK: board

    /// Reads a page's emails that haven't been deleted.
    func load(_ page: Int) {
        let gone = Set(rows(page, "deleted.jsonl").map(\.uid))
        // Quitting during a move leaves the page's count behind
        if let i = state.batches.firstIndex(where: { $0.id == page }), state.batches[i].deleted != gone.count {
            state.batches[i].deleted = gone.count
        }
        for i in ReviewItem.build(rows(page).filter { !gone.contains($0.uid) }, page: page) {
            items[i.id] = i
            looks[i.id] = nil
        }
    }

    private var handled: Set<String> {
        book.actions.reduce(into: []) { if !$1.undone { $0.formUnion($1.spared + $1.held) } }
    }

    func refresh() {
        let inReview = Set(state.batches.filter { $0.status == .ready }.map(\.id))
        let handled = handled
        let now = Date()
        let old = now - 30 * 86400
        let picked = book.actions.reduce(into: Set<String>()) { if !$1.undone { $0.formUnion($1.picked ?? []) } }
        var groups: [String: SenderGroup] = [:]
        var next = SenderBoard()
        for i in items.values where !inFlight.contains(i.id) {
            let open = !handled.contains(i.id)
            let suggested = open && i.row.isDelete && inReview.contains(i.page)
            if open, i.isNotice, i.row.date < old, ![.keep, .everything].contains(book.decisions[i.address]) { next.notices.append(i) }
            switch book.decisions[i.address] {
            case .keep: break
            case .everything: if open { next.waiting.append(i) }
            case .suggested: if suggested || open && picked.contains(i.id) { next.waiting.append(i) }
            case nil:
                groups[i.address, default: SenderGroup(address: i.address, name: i.name, items: [])].items.append(i)
                if suggested { groups[i.address]!.suggested.insert(i.id) }
            }
        }
        let newest: (ReviewItem, ReviewItem) -> Bool = { ($1.row.date, $1.id) < ($0.row.date, $0.id) }
        next.senders = groups.values.map { g in
            var g = g
            g.items.sort(by: newest)
            g.name = g.items[0].name
            g.stopped = g.items[0].row.date < now - stoppedAfter
            for i in g.items {
                let rate = pow(2, -max(0, now.timeIntervalSince(i.row.date)) / (30 * 86400)) * M_LN2
                g.perMonth += rate
                g.impact += g.suggested.contains(i.id) ? rate : rate / 4
            }
            return g
        }
        .sorted { a, b in
            // To a tenth: smaller differences are noise
            let (x, y) = ((a.impact * 10).rounded(), (b.impact * 10).rounded())
            return x != y ? x > y : a.suggested.count != b.suggested.count ? a.suggested.count > b.suggested.count
                : a.items.count != b.items.count ? a.items.count > b.items.count : a.id < b.id
        }
        next.old = next.senders.filter { $0.stopped && $0.items.count >= Self.manyEmails }.map(asAWhole)
            .sorted { $0.items.count != $1.items.count ? $0.items.count > $1.items.count : $0.id < $1.id }
        next.oneOffs = next.senders.filter { !$0.stopped && $0.suggested.count == 1 }
            .flatMap { g in g.items.filter { g.suggested.contains($0.id) } }.sorted(by: newest)
        next.notices.sort(by: newest)
        if let storage {
            let sizes = storage.sizes.merging(storage.archive?.sizes ?? [:]) { a, _ in a }
            let going = Set(next.waiting.map(\.id))
            next.biggest = Array((Array(items.values) + (storage.archive?.items ?? [])).filter {
                // Emails with documents attached are never deleted, so aren't offered
                (sizes[$0.id] ?? 0) >= Self.bigEmail && $0.row.reason != "attachment" && book.decisions[$0.address] != .keep
                    && !inFlight.contains($0.id) && !handled.contains($0.id) && !going.contains($0.id)
            }.sorted { (sizes[$0.id]!, $0.id) > (sizes[$1.id]!, $1.id) }.prefix(100))
        }
        next.stopped = next.senders.filter(\.stopped)
            .flatMap { g in g.items.filter { g.suggested.contains($0.id) } }.sorted(by: newest)
        next.suggestions = next.senders.reduce(0) { $0 + ($1.stopped ? 0 : $1.suggested.count) }
        boardVersion += 1
        board = next
    }

    /// Finishes pages with nothing left to decide, then redraws the board.
    func settle() {
        let handled = handled
        let open = Set(items.values.filter {
            $0.row.isDelete && !handled.contains($0.id) && book.decisions[$0.address] != .keep
        }.map(\.page))
        for b in state.batches where b.status == .ready && !open.contains(b.id) {
            try? update(b.id) {
                $0.status = .done
                $0.finishedAt = Date()
            }
        }
        refresh()
    }

    private func saveBook() throws {
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        try JSON.encoder().encode(book).write(to: files.senders, options: .atomic)
    }

    func edit(_ id: Int, _ change: (inout SenderAction) -> Void) throws {
        guard let i = book.actions.firstIndex(where: { $0.id == id }) else { return }
        change(&book.actions[i])
        try saveBook()
    }

    /// An old sender with fewer emails than this isn't worth a decision of its own.
    static let manyEmails = 20

    /// Suggests an old sender's emails by what it sends. One old notification can
    /// look worth keeping; thousands of them aren't. Anything that may be from a
    /// person, or a receipt or record, is left out whoever sent it.
    private func asAWhole(_ g: SenderGroup) -> SenderGroup {
        var g = g
        g.isBulk = ReviewItem.isBulk(g.address, g.items)
        g.suggested = Set(g.items.filter {
            (g.isBulk ? $0.isRoutine : g.suggested.contains($0.id) && $0.tier == .low) && !deservesALook($0)
        }.map(\.id))
        return g
    }

    // MARK: deciding

    /// Decides a sender. `picked` replaces the suggested emails with your own
    /// choice of theirs, and keeps the suggested ones you left out.
    public func decide(_ address: String, _ choice: Choice, picked: Set<String>? = nil) throws {
        guard let g = board.senders.first(where: { $0.address == address }) else { return }
        let all = Set(g.items.map(\.id))
        let chosen = picked.map { $0.intersection(all) } ?? g.suggested
        try add(
            SenderAction(
                id: 0, address: address, name: g.name, choice: choice,
                spared: choice == .suggested ? Array(g.suggested.subtracting(chosen)) : [],
                picked: choice == .suggested ? Array(chosen.subtracting(g.suggested)) : nil),
            choice == .keep ? [] : choice == .everything ? all : chosen)
    }

    /// Deletes the picked one-off emails and keeps the rest. Decides nothing
    /// about later emails from these senders.
    public func decideOneOffs(shown: [ReviewItem], picked: Set<String>) throws {
        let ids = Set(shown.map(\.id)).intersection(board.oneOffs.map(\.id))
        let chosen = ids.intersection(picked)
        guard !ids.isEmpty else { return }
        try add(
            SenderAction(
                id: 0, name: "One-off emails", choice: chosen.isEmpty ? .keep : .suggested,
                spared: Array(ids.subtracting(chosen))), chosen)
    }

    /// Deletes the picked old notices and keeps the rest. Decides nothing about
    /// later emails, and unsubscribes from nothing.
    public func decideNotices(shown: [ReviewItem], picked: Set<String>) throws {
        try decideOld("Old notices", board.notices, shown, picked)
    }

    /// The same for senders that stopped emailing you.
    public func decideStopped(shown: [ReviewItem], picked: Set<String>) throws {
        try decideOld("Senders that stopped", board.stopped, shown, picked)
    }

    func decideOld(_ name: String, _ all: [ReviewItem], _ shown: [ReviewItem], _ picked: Set<String>, wait: Bool = true) throws {
        let ids = Set(shown.map(\.id)).intersection(all.map(\.id))
        let chosen = ids.intersection(picked)
        guard !ids.isEmpty else { return }
        try add(
            SenderAction(
                id: 0, name: name, choice: chosen.isEmpty ? .keep : .suggested,
                spared: Array(ids.subtracting(chosen)), notices: true), chosen, wait: wait)
    }

    /// Moves the emails that decisions you made earlier cover.
    public func applyEarlierDecisions() throws { try apply(board.waiting) }

    private func apply(_ emails: [ReviewItem]) throws {
        guard !emails.isEmpty else { return }
        try add(SenderAction(id: 0, name: "Senders you already decided", choice: .suggested), Set(emails.map(\.id)))
    }

    /// Whether emails your decisions cover go to Trash as they're scanned. Off
    /// until you turn it on, which also moves those waiting now.
    public var deletesByItself: Bool {
        get { config.autoDelete == true }
        set {
            config.autoDelete = newValue
            deleteDecided()
        }
    }

    /// Leaves out what an undo brought back: deleting that again is up to you.
    func deleteDecided() {
        guard deletesByItself, moving == nil, ops.isEmpty else { return }
        try? apply(board.waiting.filter { book.returned?.contains($0.id) != true })
    }

    private func add(_ new: SenderAction, _ uids: Set<String>, wait: Bool = true) throws {
        try checkCommandLineTool()
        let old = book
        var a = new
        a.id = (book.actions.map(\.id).max() ?? 0) + 1
        a.pages = state.batches.filter { $0.status == .ready }.map(\.id)
        if let address = a.address {
            a.replaced = book.decisions[address]
            book.decisions[address] = a.choice
        }
        book.actions.append(a)
        do { try saveBook() } catch {
            book = old
            throw error
        }
        inFlight.formUnion(uids)
        if !uids.isEmpty { enqueue(.move(a.id, uids.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }, due: Date() + (wait ? cooldown : 0))) }
        settle()
    }

    /// The decision Undo would take back.
    public var lastAction: SenderAction? { book.actions.last { !$0.undone && !isRestoring($0.id) } }

    public func isRestoring(_ id: Int) -> Bool {
        restoring == id || ops.contains { if case .restore(id) = $0 { true } else { false } }
    }

    /// Takes a decision back, returning its emails from Trash to the INBOX.
    public func undo(_ id: Int) throws {
        guard let a = book.actions.first(where: { $0.id == id }), !a.undone, !isRestoring(id) else { return }
        try checkCommandLineTool()
        if a.name == "Old clutter" { stopClearing() }
        // Not started yet: nothing to bring back
        ops.removeAll {
            guard case .move(id, let uids, _) = $0 else { return false }
            inFlight.subtract(uids)
            book.returned = (book.returned ?? []).union(uids)
            return true
        }
        nap?.cancel()
        if a.moved.isEmpty, !movingIDs.contains(id) { try markUndone(id) } else { enqueue(.restore(id)) }
        settle()
    }

    private func markUndone(_ id: Int) throws {
        guard let a = book.actions.first(where: { $0.id == id }) else { return }
        if let address = a.address { book.decisions[address] = a.replaced }
        try edit(id) {
            $0.undone = true
            $0.error = nil
        }
        for p in a.pages where batch(p)?.status == .done {
            try update(p) {
                $0.status = .ready
                $0.finishedAt = nil
            }
        }
    }

    // MARK: moving

    private func enqueue(_ op: MoveOp) {
        ops.append(op)
        nap?.cancel()
        guard mover == nil else { return }
        mover = Task {
            while let next = await nextOps() { await perform(next) }
            mover = nil
        }
    }

    /// Putting emails back starts at once. A delete waits until `cooldown` after
    /// its own decision, however many others you make meanwhile. Those that have
    /// waited go together, as a server may count commands rather than emails.
    private func nextOps() async -> [MoveOp]? {
        while !ops.isEmpty {
            if let i = ops.firstIndex(where: { if case .restore = $0 { true } else { false } }) { return [ops.remove(at: i)] }
            let left = nextMove?.timeIntervalSinceNow ?? 0
            if left <= 0 {
                var (ready, n) = ([ops.removeFirst()], 0)
                if case .move(_, let uids, _) = ready[0] { n = uids.count }
                while case .move(_, let uids, let due)? = ops.first, due <= Date(), n + uids.count <= Self.together {
                    ready.append(ops.removeFirst())
                    n += uids.count
                }
                return ready
            }
            let sleep = Task { _ = try? await Task.sleep(for: .seconds(left)) }
            nap = sleep
            await sleep.value
            nap = nil
        }
        return nil
    }

    /// The most emails of different decisions to move in one go.
    static let together = 100

    /// When the next queued delete may start.
    public var nextMove: Date? {
        ops.lazy.compactMap { if case .move(_, _, let due) = $0 { due } else { nil } }.first
    }

    /// When this decision's delete may start, if it hasn't.
    public func due(_ id: Int) -> Date? {
        ops.lazy.compactMap { if case .move(id, _, let due) = $0 { due } else { nil } }.first
    }

    /// True while deletes are queued but none has started.
    public var isCooling: Bool { moving == nil && !ops.isEmpty }

    /// How many emails of this decision haven't started moving.
    public func queued(_ id: Int) -> Int {
        ops.reduce(0) { n, op in if case .move(id, let uids, _) = op { n + uids.count } else { n } }
    }

    private func perform(_ next: [MoveOp]) async {
        var again = false
        if let box = try? mailbox() {
            await box.bePatient(moveDelays) { delay in
                Task { @MainActor [weak self] in
                    guard let self, self.moving != nil else { return }
                    let time = (Date() + TimeInterval(delay.components.seconds)).formatted(date: .omitted, time: .shortened)
                    self.moving = "The mail server asked us to slow down or is having trouble. Carrying on at \(time)"
                }
            }
        }
        if case .restore(let id) = next[0] {
            restoring = id
            moving = "Putting emails back"
            do { try await restore(id) } catch { try? edit(id) { $0.error = error.localizedDescription } }
        } else {
            var chosen: [Int: [String]] = [:]
            for case .move(let id, let uids, _) in next { chosen[id] = uids }
            movingIDs = Set(chosen.keys)
            moving = "Moving \(chosen.values.reduce(0) { $0 + $1.count }.formatted()) to Trash"
            var moved = await move(chosen.mapValues { $0.filter { !Archive.isArchived($0) } }.filter { !$0.value.isEmpty })
            for (id, uids) in chosen {
                let archived = uids.filter(Archive.isArchived)
                if !archived.isEmpty {
                    do { try await moveArchived(id, archived, try mailbox()) } catch {
                        moved = false
                        try? edit(id) { $0.error = error.localizedDescription }
                    }
                }
                inFlight.subtract(uids)
                unsubscribe(after: id)
            }
            // A scan may have found more while this waited. Not after a failure, which would repeat
            again = moved
        }
        movingIDs = []
        restoring = nil
        moving = nil
        settle()
        if again { deleteDecided() }
        if case .move = next[0] { clearAfter(again) }
    }

    private func mailbox() throws -> Mailbox {
        if let hands { return hands }
        let m = try connect()
        hands = m
        return m
    }

    /// Moves the emails of several decisions in shared batches. Only the
    /// decisions with emails left behind get the error; false if any did.
    private func move(_ chosen: [Int: [String]]) async -> Bool {
        if chosen.isEmpty { return true }
        var left = chosen.mapValues(Set.init)
        do {
            try await move(chosen, &left)
            return true
        } catch {
            let behind = left.filter { !$0.value.isEmpty }.keys
            for id in behind.isEmpty ? Array(chosen.keys) : Array(behind) {
                try? edit(id) { $0.error = error.localizedDescription }
            }
            return false
        }
    }

    private func move(_ chosen: [Int: [String]], _ left: inout [Int: Set<String>]) async throws {
        let box = try mailbox()
        let (validity, before) = try await box.inbox()
        let present = Set(before.map(String.init))
        var owner: [String: Int] = [:]
        for id in chosen.keys.sorted() { for u in chosen[id]! where owner[u] == nil { owner[u] = id } }
        let pages = Set(owner.keys.compactMap { items[$0]?.page })
        guard pages.allSatisfy({ batch($0)?.uidvalidity == nil || batch($0)?.uidvalidity == validity }) else {
            throw ReaperError("The mail server renumbered the INBOX since these emails were scanned: nothing was deleted")
        }
        items = items.filter { present.contains($0.key) }  // deleted somewhere else
        let todo = chosen.keys.sorted().flatMap { id in chosen[id]!.filter { owner[$0] == id }.compactMap { items[$0] } }
        for id in chosen.keys { left[id] = Set(todo.map(\.id).filter { owner[$0] == id }) }
        var sent: Set<String> = []
        var unread: Set<String> = []
        defer { for p in pages { countDeleted(p) } }
        // Big emails are held in memory a few at a time
        let isBig = { [storage] (i: ReviewItem) in (storage?.sizes[i.id] ?? 0) >= Self.bigEmail }
        let batches = [(todo.filter { !isBig($0) }, box.server.moveBatch), (todo.filter(isBig), min(Self.bigBatch, box.server.moveBatch))]
            .flatMap { list, n in stride(from: 0, to: list.count, by: n).map { Array(list[$0..<min($0 + n, list.count)]) } }
        var done = 0
        for all in batches {
            done += all.count
            if let last = lastBatch { try await Task.sleep(until: last + box.server.moveGap, clock: .continuous) }
            let raw = try await box.patiently(all.count > 1 ? moveDelays : []) { box in
                var raw: [String: Data] = [:]
                for j in stride(from: 0, to: all.count, by: Mailbox.fetchBatch) {
                    raw.merge(try await box.fetch(all[j..<min(j + Mailbox.fetchBatch, all.count)].map(\.id))) { a, _ in a }
                }
                return raw
            }
            // Undone while waiting: stays where it is
            let undone = all.filter { isRestoring(owner[$0.id]!) }
            if !undone.isEmpty {
                book.returned = (book.returned ?? []).union(undone.map(\.id))
                for u in undone { left[owner[u.id]!]?.remove(u.id) }
            }
            let chunk = all.filter { !isRestoring(owner[$0.id]!) }
            if chunk.isEmpty { continue }
            // The server didn't hand these over: not checked, so not moved, but not held back for good
            let missing = Set(chunk.map(\.id)).subtracting(raw.keys)
            unread.formUnion(missing)
            let config = config
            let sure = await Task.detached { [raw] in
                chunk.filter { item in
                    guard let data = raw[item.id] else { return false }
                    return Self.isSafe(Email(uid: item.id, raw: data), toDelete: item.row, config)
                }
            }.value
            let copies = try await box.moveToTrash(sure.map(\.id))
            lastBatch = .now
            for s in sure {
                try JSON.append(s.row, to: files.batch(s.page).appending(path: "deleted.jsonl"))
                items[s.id] = nil
            }
            sent.formUnion(sure.map(\.id))
            let kept = Set(chunk.map(\.id)).subtracting(sure.map(\.id)).subtracting(missing)
            for (id, mine) in Dictionary(grouping: chunk, by: { owner[$0.id]! }) {
                let ids = Set(mine.map(\.id))
                try edit(id) {
                    $0.held += kept.intersection(ids)
                    $0.moved += sure.filter { ids.contains($0.id) }.map { .init(uid: $0.id, page: $0.page, trash: copies.uids[$0.id]) }
                    if let v = copies.validity { $0.trashValidity = v }
                }
                left[id]?.subtract(ids.subtracting(missing))
            }
            moving = "Moving to Trash: \(done.formatted()) of \(todo.count.formatted())"
        }
        let after = Set(try await box.inbox().uids.map(String.init))
        let stuck = sent.intersection(after)
        if !stuck.isEmpty {
            for p in pages {
                try editLines(p, "deleted.jsonl") { stuck.contains($0.uid) ? nil : $0 }
                load(p)
            }
            for (id, uids) in Dictionary(grouping: stuck, by: { owner[$0]! }) {
                try edit(id) { $0.moved.removeAll { stuck.contains($0.uid) } }
                left[id]?.formUnion(uids)
            }
            throw ReaperError("\(stuck.count.formatted()) emails are unexpectedly still in the INBOX")
        }
        let failed = unread.intersection(after)
        guard failed.isEmpty else {
            throw ReaperError("The mail server couldn't show \(failed.count.formatted()) emails, so they're still in the INBOX")
        }
    }

    private func restore(_ id: Int) async throws {
        guard let a = book.actions.first(where: { $0.id == id }) else { return }
        let box = try mailbox()
        let validity = try await box.inbox().validity
        guard Set(a.moved.map(\.page)).allSatisfy({ batch($0)?.uidvalidity == nil || batch($0)?.uidvalidity == validity }) else {
            throw ReaperError("The mail server renumbered the INBOX. Restore these emails from Trash in your mail app.")
        }
        let archived = try await restoreArchived(id, a, box)
        let known = a.moved.filter { $0.trash != nil && $0.folder == nil }
        var back: Set<String> = []
        for i in stride(from: 0, to: known.count, by: box.server.moveBatch) {
            if i > 0 { try await Task.sleep(for: box.server.moveGap) }
            let chunk = known[i..<min(i + box.server.moveBatch, known.count)]
            let new = try await box.restore(chunk.map { $0.trash! }, validity: a.trashValidity ?? "")
            for (page, moved) in Dictionary(grouping: chunk, by: \.page) {
                var names: [String: String] = [:]
                for m in moved { names[m.uid] = new[m.trash!] }
                // Back in the INBOX under new numbers
                try editLines(page, "report.jsonl") { row in
                    var row = row
                    if let n = names[row.uid] { row.uid = n }
                    return row
                }
                try editLines(page, "deleted.jsonl") { names[$0.uid] == nil ? $0 : nil }
                try edit(id) { $0.moved.removeAll { names[$0.uid] != nil && $0.page == page } }
                back.formUnion(names.values)
                for (old, new) in names {
                    let (date, size) = (storage?.dates.removeValue(forKey: old), storage?.sizes.removeValue(forKey: old))
                    if let date { storage?.dates[new] = date }
                    if let size { storage?.sizes[new] = size }
                }
                book.returned = (book.returned ?? []).union(names.values)
                load(page)
                countDeleted(page)
            }
        }
        let missing = back.subtracting(try await box.inbox().uids.map(String.init))
        let left = (book.actions.first { $0.id == id }?.moved.count ?? 0) + missing.count
        guard left == 0 else {
            throw ReaperError("\(left.formatted()) emails couldn't be put back. Look for them in Trash in your mail app.")
        }
        if !back.isEmpty || archived { book.undoWorks = true }
        try markUndone(id)
        if archived, await !loadArchive(box), let own = try? connect() {  // they have new numbers
            Task {
                await listArchive(own)
                await own.close()
            }
        }
    }

    private func countDeleted(_ page: Int) {
        let n = rows(page, "deleted.jsonl").count
        try? update(page) {
            $0.deleted = n
            $0.marked = n
        }
    }

    /// Changes or drops (nil) rows of a page's file, leaving other lines as they are.
    func editLines(_ page: Int, _ name: String, _ change: (ReportRow) -> ReportRow?) throws {
        let url = files.batch(page).appending(path: name)
        guard let data = try? Data(contentsOf: url) else { return }
        var out = Data()
        for line in data.split(separator: 0x0A) {
            guard let row = try? JSON.decoder.decode(ReportRow.self, from: Data(line)) else {
                out += line + [0x0A]
                continue
            }
            guard let new = change(row) else { continue }
            out += (new == row ? Data(line) : try JSON.encoder().encode(new)) + [0x0A]
        }
        try out.write(to: url, options: .atomic)
    }

    /// Last look before a delete: still the reviewed email, and no hard keep applies.
    nonisolated static func isSafe(_ e: Email, toDelete seen: ReportRow, _ c: Config) -> Bool {
        var e = e
        e.attachments = e.files
        return e.sender == seen.sender && e.subject == seen.subject
            && Filters.attachments(e, c) == nil && Filters.keywords(e, c) == nil
            && Filters.whitelist(e, c) == nil
    }

    // MARK: reading

    /// Fetches one email to read, without marking it read.
    public func read(_ item: ReviewItem) async throws -> Email {
        let raw: Data?
        if item.isArchived, let a = storage?.archive {
            let uid = Archive.uid(item.id)
            raw = try await mailbox().fetch([uid], in: a)[uid]
        } else {
            raw = try await mailbox().fetch([item.id])[item.id]
        }
        guard let raw else {
            throw ReaperError("This email isn't there any more")
        }
        let e = Email(uid: item.id, raw: raw)
        guard e.sender == item.row.sender, e.subject == item.row.subject else {
            throw ReaperError("The mail server renumbered the INBOX since this email was scanned")
        }
        return e
    }
}
