import Foundation

/// The biggest archived emails, offered under "Biggest emails". The app reads
/// their headers and sizes only, and suggests nothing here.
///
/// Sent mail is left out: servers such as Gmail keep it in the same folder, so
/// anything that's also in the Sent folder, or from this account, is skipped.
public struct Archive: Sendable {
    var folder: String  // as the server lists it
    var validity: String
    var items: [ReviewItem] = []
    var sizes: [String: Int] = [:]

    /// Message numbers are per folder: a prefix keeps these apart from the INBOX's.
    static let prefix = "archive-"
    static func isArchived(_ id: String) -> Bool { id.hasPrefix(prefix) }
    static func uid(_ id: String) -> String { String(id.dropFirst(prefix.count)) }
}

extension ReviewItem {
    public var isArchived: Bool { Archive.isArchived(id) }
}

extension Mailbox {
    struct Folder {
        var flags: String
        var name: String
    }

    static func folders(_ c: IMAPConnection) async throws -> [Folder] {
        try await c.command("LIST \"\" \"*\"").compactMap { r in
            guard let g = listed.groups(r.text) else { return nil }
            return Folder(flags: g[1].lowercased(), name: r.literals.first.map { "\"\(String(decoding: $0, as: UTF8.self))\"" } ?? g[2])
        }
    }

    private static func opened(_ c: IMAPConnection, _ verb: String, _ folder: String) async throws -> String? {
        try await c.command("\(verb) \(folder)").lazy.compactMap { validity.groups($0.text)?[1] }.first
    }

    private static func sizes(_ c: IMAPConnection, atLeast: Int) async throws -> [(uid: String, size: Int)] {
        try await c.command("UID FETCH 1:* (UID RFC822.SIZE)").compactMap { r in
            guard let u = uid.groups(r.text)?[1], let n = size.groups(r.text).flatMap({ Int($0[1]) }), n >= atLeast else { return nil }
            return (u, n)
        }
    }

    private static func headers(_ c: IMAPConnection, _ uids: [String], _ fields: String) async throws -> [String: Data] {
        var out: [String: Data] = [:]
        for i in stride(from: 0, to: uids.count, by: 250) {
            let set = uids[i..<min(i + 250, uids.count)].joined(separator: ",")
            for r in try await c.command("UID FETCH \(set) (UID BODY.PEEK[HEADER.FIELDS (\(fields))])") {
                if let u = uid.groups(r.text)?[1], let raw = r.literals.first { out[u] = raw }
            }
        }
        return out
    }

    private static func messageID(_ header: Data) -> String? {
        MIMEMessage.parse(header).header("message-id").map(\.stripped).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Archived emails of at least this size that aren't in the INBOX or Sent and
    /// that `wanted` accepts, biggest first. Standard IMAP; opens folders read-only.
    /// Nil if the server has no archive, or sent mail can't be told apart in it.
    func archive(atLeast: Int, limit: Int, extensions: [String], wanted: @escaping @Sendable (Email) -> Bool) async throws -> Archive? {
        try await exclusive("") { c in
            let folders = try await Self.folders(c)
            func marked(_ flag: String) -> String? { folders.first { $0.flags.components(separatedBy: " ").contains(flag) }?.name }
            guard let folder = marked("\\all") ?? marked("\\archive"), let sent = marked("\\sent") else { return nil }

            // The same message has other numbers in other folders, but one Message-ID
            var elsewhere: Set<String> = []
            for f in ["INBOX", sent] {
                _ = try await Self.opened(c, "EXAMINE", f)
                let big = try await Self.sizes(c, atLeast: atLeast * 9 / 10).map(\.uid)
                elsewhere.formUnion(try await Self.headers(c, big, "MESSAGE-ID").values.compactMap(Self.messageID))
            }

            guard let validity = try await Self.opened(c, "EXAMINE", folder) else { return nil }
            var out = Archive(folder: folder, validity: validity)
            let big = try await Self.sizes(c, atLeast: atLeast).sorted { ($0.size, $0.uid) > ($1.size, $1.uid) }
            for i in stride(from: 0, to: big.count, by: 250) where out.items.count < limit {
                let part = big[i..<min(i + 250, big.count)]
                let uids = part.map(\.uid)
                let heads = try await Self.headers(c, uids, "FROM SUBJECT DATE MESSAGE-ID")
                // Emails with documents attached are never deleted, so aren't offered
                var documents: Set<String> = []
                for r in try await c.command("UID FETCH \(uids.joined(separator: ",")) (UID BODYSTRUCTURE)") {
                    guard let u = Self.uid.groups(r.text)?[1] else { continue }
                    let text = r.text.lowercased()
                    let names = r.literals.map { String(decoding: $0, as: UTF8.self).lowercased() }
                    if extensions.contains(where: { e in text.contains(e.lowercased() + "\"") || names.contains { $0.hasSuffix(e.lowercased()) } }) {
                        documents.insert(u)
                    }
                }
                for (u, n) in part where out.items.count < limit && !documents.contains(u) {
                    // One without a Message-ID could be sent mail: leave it out
                    guard let head = heads[u], let mid = Self.messageID(head), !elsewhere.contains(mid) else { continue }
                    let e = Email(uid: Archive.prefix + u, raw: head)
                    guard wanted(e) else { continue }
                    let row = ReportRow(uid: e.uid, operation: "keep", reason: nil, aiModel: nil, date: e.date, sender: e.sender, subject: e.subject, unsubscribe: nil)
                    out.items.append(ReviewItem(row, page: 0, now: Date()))
                    out.sizes[e.uid] = n
                }
            }
            return out
        }
    }

    private static func check(_ found: String?, _ expected: String) throws {
        guard found == expected else {
            throw IMAPError(message: "The mail server renumbered the archive since these emails were listed: nothing was deleted", reconnect: false)
        }
    }

    /// Whole archived messages by UID, without marking them read.
    func fetch(_ uids: [String], in a: Archive) async throws -> [String: Data] {
        guard !uids.isEmpty, uids.allSatisfy({ Int($0) != nil }) else { return [:] }
        return try await exclusive("") { c in
            try Self.check(try await Self.opened(c, "EXAMINE", a.folder), a.validity)
            var out: [String: Data] = [:]
            for r in try await c.command("UID FETCH \(uids.joined(separator: ",")) (UID BODY.PEEK[])") {
                if let u = Self.uid.groups(r.text)?[1], let raw = r.literals.first { out[u] = raw }
            }
            return out
        }
    }

    /// Moves archived messages to Trash. Only with MOVE, in one step: expunging
    /// from an archive folder could destroy the message.
    func moveToTrash(_ uids: [String], in a: Archive) async throws -> (copies: Copies, left: Set<String>) {
        guard !uids.isEmpty else { return (Copies(), []) }
        guard uids.allSatisfy({ Int($0) != nil }) else { throw ReaperError("not a message number") }
        let set = uids.joined(separator: ",")
        return try await exclusive("") { c in
            guard c.capabilities.contains("MOVE"), c.capabilities.contains("UIDPLUS") else {
                throw IMAPError(message: "This mail server can't move archived emails safely; none were deleted", reconnect: false)
            }
            let trash = try await Self.trash(c)
            try Self.check(try await Self.opened(c, "SELECT", a.folder), a.validity)
            let copies = Self.copies(try await c.command("UID MOVE \(set) \(trash)"))
            let left = try await c.command("UID FETCH \(set) (UID FLAGS)").compactMap { Self.uid.groups($0.text)?[1] }
            return (copies, Set(left))
        }
    }
}

extension ReviewService {
    static let bigEmail = 1_000_000
    static let bigBatch = 4

    static let archiveTries = 10

    /// Lists the archive, trying again later while the server has trouble.
    func listArchive(_ box: Mailbox) async {
        for i in 0..<Self.archiveTries {
            if await loadArchive(box) { return }
            await box.close()
            guard i < Self.archiveTries - 1 else { break }
            do { try await Task.sleep(for: retryDelays[min(i, retryDelays.count - 1)]) } catch { return }
        }
        storage?.archiveNote = "The mail server couldn't list archived emails. The app tries again when you next open it. "
    }

    /// Lists the biggest archived emails, after the INBOX's sizes are known.
    /// False if it's worth trying again later.
    func loadArchive(_ box: Mailbox) async -> Bool {
        var done = true
        let me = email.lowercased()
        let config = config
        let kept = Set(book.decisions.filter { $0.value == .keep }.keys)
        storage?.archiveNote = "Still looking through your archive. "
        var found: Archive?
        do {
            found = try await box.archive(atLeast: Self.bigEmail, limit: 100, extensions: config.importantExtensions) { e in
            let from = ReviewItem.address(e.sender)
            return from != me && !kept.contains(from) && Filters.keywords(e, config) == nil && Filters.whitelist(e, config) == nil
            }
            storage?.archiveNote = found == nil ? "This server's archive can't be told from sent mail, so it isn't listed. " : nil
        } catch where Self.isPassing(error) {
            storage?.archiveNote = "Archived emails aren't listed yet: the mail server is having trouble, so the app will try again. "
            done = false
        } catch { storage?.archiveNote = "Couldn't list archived emails: \(error.localizedDescription). " }
        storage?.archive = found
        refresh()
        return done
    }

    /// The same last check as for the INBOX, then Trash.
    func moveArchived(_ id: Int, _ ids: [String], _ box: Mailbox) async throws {
        guard let archive = storage?.archive else { throw ReaperError("The archive needs listing again: none of it was deleted") }
        let known = Dictionary(uniqueKeysWithValues: archive.items.map { ($0.id, $0) })
        let todo = ids.compactMap { known[$0] }
        for i in stride(from: 0, to: todo.count, by: Self.bigBatch) {
            if i > 0 { try await Task.sleep(for: box.server.moveGap) }
            let chunk = Array(todo[i..<min(i + Self.bigBatch, todo.count)])
            let raw = try await box.fetch(chunk.map { Archive.uid($0.id) }, in: archive)
            let config = config
            let sure = await Task.detached {
                chunk.filter { item in
                    guard let data = raw[Archive.uid(item.id)] else { return false }
                    return Self.isSafe(Email(uid: item.id, raw: data), toDelete: item.row, config)
                }
            }.value
            let (copies, left) = try await box.moveToTrash(sure.map { Archive.uid($0.id) }, in: archive)
            let gone = sure.filter { !left.contains(Archive.uid($0.id)) }
            let ids = Set(gone.map(\.id))
            storage?.archive?.items.removeAll { ids.contains($0.id) }
            try edit(id) {
                $0.held += Set(chunk.map(\.id)).subtracting(sure.map(\.id))
                $0.moved += gone.map { .init(uid: $0.id, page: 0, trash: copies.uids[Archive.uid($0.id)], folder: archive.folder) }
                if let v = copies.validity { $0.trashValidity = v }
            }
            guard left.isEmpty else { throw ReaperError("\(left.count.formatted()) emails are unexpectedly still in the archive") }
            moving = "Moving to Trash: \(min(i + chunk.count, todo.count).formatted()) of \(todo.count.formatted()) archived"
        }
    }

    /// Puts archived emails back in the folder they came from.
    func restoreArchived(_ id: Int, _ a: SenderAction, _ box: Mailbox) async throws -> Bool {
        var back = false
        for (folder, moved) in Dictionary(grouping: a.moved.filter { $0.folder != nil && $0.trash != nil }, by: { $0.folder! }) {
            for i in stride(from: 0, to: moved.count, by: box.server.moveBatch) {
                if i > 0 { try await Task.sleep(for: box.server.moveGap) }
                let chunk = moved[i..<min(i + box.server.moveBatch, moved.count)]
                let new = try await box.restore(chunk.map { $0.trash! }, validity: a.trashValidity ?? "", to: folder)
                try edit(id) { $0.moved.removeAll { $0.folder == folder && $0.trash.map { new[$0] != nil } == true } }
                if !new.isEmpty { back = true }
            }
        }
        return back
    }
}
