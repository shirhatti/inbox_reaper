import Foundation
import Testing

@testable import ReaperCore

private func message(_ subject: String, from: String = "Shop <news@shop.example>", body: String = "Hello") -> String {
    "From: \(from)\r\nSubject: \(subject)\r\nDate: Mon, 6 Jan 2020 10:00:00 +0000\r\nList-Unsubscribe: <https://shop.example/u>\r\nContent-Type: text/plain\r\n\r\n\(body)\r\n"
}

/// Four expired codes (proposed deletes) and two ordinary emails.
private let mail: [Int: String] = [
    11: message("Your verification code"), 12: message("Lunch?", from: "Ann Lee <ann.lee@example.org>"),
    13: message("Your login code"), 14: message("Your security code"), 15: message("Notes"),
    16: message("Your access code"),
]

@MainActor private func service(_ server: FakeIMAP, plan: AIPlan = .off, home: URL? = nil, local: LocalClassifier? = nil) throws -> ReviewService {
    let home = home ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let box = server.mailbox
    let s = try ReviewService(email: "me@example.com", home: home, local: local, claudeKey: { nil }) { box }
    s.config.plan = plan
    s.takesMail = { _ in true }
    s.cooldown = 0
    s.stoppedAfter = .infinity  // the test emails are from 2020
    s.refresh()
    return s
}

@MainActor @Suite(.serialized) struct ServiceTests {
    private func scan(_ s: ReviewService, _ n: Int = 6) async throws {
        try s.scanNextPage(n)
        await s.wait()
    }
    private let shop = "news@shop.example"
    private func group(_ s: ReviewService, _ address: String) -> SenderGroup? { s.board.senders.first { $0.address == address } }
    private func newHome() -> URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }

    @Test func scanningChangesNothing() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 5)
        let b = try #require(s.pages.first)
        #expect(b.status == .ready && b.size == 5 && b.remainingAfter == 1)
        #expect(s.board.senders.map(\.address) == [shop, "ann.lee@example.org"])
        #expect(s.board.senders[0].suggested == ["13", "14", "16"] && s.board.senders[0].items.count == 4)
        #expect(server.inbox.count == 6)
        for verb in ["STORE", "COPY", "MOVE", "EXPUNGE", "SELECT"] { #expect(server.seen(verb).isEmpty) }
    }

    @Test func deletesSuggestedAndUndoPutsThemBack() async throws {
        for move in [true, false] {
            let server = try await FakeIMAP(mail)
            server.move = move
            let home = newHome()
            let s = try service(server, home: home)
            try await scan(s)
            try s.decide(shop, .suggested)
            #expect(s.board.suggestions == 0 && s.undoWorks == false)  // gone from the list at once
            await s.wait()
            #expect(server.inbox.keys.sorted() == [12, 15] && server.trash.count == 4)
            #expect(s.pages[0].status == .done && s.pages[0].deleted == 4)
            #expect(UnsubscribeSender.list(s.rows(1, "deleted.jsonl")).first?.count == 4)

            // Undo still works after reopening the app
            let again = try service(server, home: home)
            #expect(again.board.senders.map(\.address) == ["ann.lee@example.org"] && again.board.waiting.isEmpty)
            try again.undo(try #require(again.lastAction).id)
            await again.wait()
            #expect(again.actions[0].undone && again.actions[0].error == nil && again.undoWorks)
            #expect(server.inbox.count == 6 && again.pages[0].status == .ready && again.pages[0].deleted == 0)
            #expect(group(again, shop)?.suggested.count == 4 && again.rows(1, "deleted.jsonl").isEmpty)
            // They came back under new numbers: not scanned as new, and can be deleted again
            #expect(group(again, shop)!.suggested.allSatisfy { Int($0)! > 16 })
            try again.scanNextPage(6)
            await again.wait()
            #expect(again.job?.message == "No unreviewed emails left")
            try again.decide(shop, .suggested)
            await again.wait()
            #expect(server.inbox.keys.sorted() == [12, 15])
        }
    }

    @Test func undoBeforeAMoveStartsNeverTouchesMail() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        try s.decide(shop, .suggested)
        try s.undo(1)
        await s.wait()
        #expect(server.inbox.count == 6 && server.seen("COPY").isEmpty && group(s, shop)?.suggested.count == 4)
    }

    @Test func picksReplaceSuggestions() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        // 15 was kept by the AI; 16 was suggested; 12 is another sender's
        try s.decide(shop, .suggested, picked: ["11", "15", "12"])
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 13, 14, 16])
        #expect(s.pages[0].status == .done && s.board.waiting.isEmpty)
    }

    @Test func everythingStillHonoursHardKeeps() async throws {
        var inbox = mail
        inbox[17] = message("Your lease").replacingOccurrences(
            of: "Content-Type: text/plain", with: "Content-Type: text/plain; name=\"lease.pdf\"\r\nContent-Disposition: inline; filename=\"lease.pdf\"")
        let server = try await FakeIMAP(inbox)
        let s = try service(server)
        try await scan(s, 7)
        try s.decide(shop, .everything)
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 17] && s.actions[0].held == ["17"])
        #expect(s.board.waiting.isEmpty && s.pages[0].status == .done)
    }

    @Test func decisionsCarryToLaterScansButNothingMovesByItself() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 3)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(server.inbox.keys.sorted() == [11, 12, 13, 15])
        try await scan(s, 3)
        #expect(group(s, shop) == nil && Set(s.board.waiting.map(\.id)) == ["11", "13"])
        #expect(server.inbox.count == 4 && s.pages[0].status == .ready)
        try s.applyEarlierDecisions()
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 15] && s.pages[0].status == .done)
    }

    @Test func decidedSendersCanBeDeletedAutomatically() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 3)
        try s.decide(shop, .suggested)
        await s.wait()
        try await scan(s, 1)
        #expect(server.inbox.keys.sorted() == [11, 12, 13, 15])
        s.deletesByItself = true  // takes the one waiting
        await s.wait()
        #expect(server.inbox.keys.sorted() == [11, 12, 15])
        try await scan(s, 2)
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 15] && s.actions.count == 3)

        try s.undo(3)
        await s.wait()
        #expect(server.inbox.count == 3 && s.board.waiting.count == 1)
        s.deleteDecided()  // what you brought back stays
        await s.wait()
        #expect(server.inbox.count == 3 && s.actions.count == 3)
        try s.applyEarlierDecisions()
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 15])
    }

    @Test func ranksByFutureMailAndSetsStoppedSendersAside() async throws {
        let old = "Old <old@old.example>", often = "Often <often@often.example>"
        var box = Dictionary(uniqueKeysWithValues: (1...4).map { ($0, message("Your login code", from: old)) })
        for i in 5...6 { box[i] = message("Your login code", from: often) }
        let server = try await FakeIMAP(box)
        let s = try service(server)
        try await scan(s)
        #expect(s.board.senders.map(\.address) == ["old@old.example", "often@often.example"])  // both long ago: by count
        for i in ["5", "6"] { s.items[i]!.row.date = Date() - 86400 }
        s.stoppedAfter = 365 * 86400
        s.refresh()
        #expect(s.board.senders.map(\.address) == ["often@often.example", "old@old.example"])
        #expect(s.board.senders.map(\.stopped) == [false, true])
        #expect(abs(s.board.senders[0].perMonth - 1.35) < 0.02 && s.board.suggestions == 2 && s.board.stopped.count == 4)

        s.unsubscriber = { _ in "200" }
        s.grace = .zero
        try s.decideStopped(shown: s.board.stopped, picked: ["1", "2", "3", "4"])
        await s.wait()
        #expect(server.inbox.keys.sorted() == [5, 6] && s.unsubscribed.isEmpty && s.unsubscribeSenders().isEmpty)
    }

    @Test func skipsUnsubscribingFromSendersThatStopped() async throws {
        let server = try await FakeIMAP(mail.mapValues {
            $0.replacingOccurrences(of: "List-Unsubscribe:", with: "List-Unsubscribe-Post: List-Unsubscribe=One-Click\r\nList-Unsubscribe:")
        })
        let s = try service(server)
        s.unsubscriber = { _ in "200" }
        s.grace = .zero
        try await scan(s)
        s.stoppedAfter = 365 * 86400
        try s.decide(shop, .everything)
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12] && s.unsubscribed.isEmpty && s.unsubscribeSenders().isEmpty)
        s.stoppedAfter = .infinity
        #expect(state(s, shop) == .ready)
    }

    @Test func readsSizesAndStorage() async throws {
        let server = try await FakeIMAP(mail)
        #expect(try await server.mailbox.overview().sizes == Dictionary(uniqueKeysWithValues: mail.map { ("\($0)", $1.utf8.count) }))
        let q = try await server.mailbox.quota()
        #expect(q?.used == 14_000_000 * 1024 && q?.limit == 15 << 30)
    }

    @Test func incomingRateAveragesWholeDays() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = utc.startOfDay(for: now)
        func at(_ daysAgo: Int) -> Date { today - Double(daysAgo) * 86400 + 60 }
        // 2 a day for 40 days, 1 of them kept; then 1 a day for the last 8; and today's
        var emails = (9...48).flatMap { [(date: at($0), stayed: true, waiting: true), (date: at($0), stayed: false, waiting: false)] }
        emails += (1...8).map { (date: at($0), stayed: true, waiting: false) }
        emails += [(date: at(0), stayed: true, waiting: false), (date: Date(timeIntervalSince1970: 0), stayed: true, waiting: false)]
        let r = IncomingRate.build(emails, began: at(9), now: now, calendar: utc)
        #expect(r.days.count == 42 && r.days.last!.date == today - 86400)
        #expect(r.days[0].arrivedAverage == 2 && r.days[0].stayedAverage == 1 && r.days[0].decidedAverage == 0)
        #expect(r.days.last!.arrivedAverage == 1 && r.before == 2 && r.since == 1)
        let early = IncomingRate.build(emails, began: at(3), now: now, calendar: utc)
        #expect(early.since == nil && early.before != nil)
        #expect(IncomingRate.build([], began: nil).days.isEmpty)
    }

    @Test func offersBigArchivedEmailsButNeverSentOnes() async throws {
        func big(_ id: String?, _ from: String = "Trips <trips@trips.example>", kb: Int = 1200) -> String {
            "From: \(from)\r\nSubject: Photos \(id ?? "none")\r\nDate: Mon, 6 Jan 2020 10:00:00 +0000\r\n"
                + (id.map { "Message-ID: <\($0)@x>\r\n" } ?? "") + "\r\n" + String(repeating: String(repeating: "a", count: 78) + "\r\n", count: kb * 1000 / 80)
        }
        var inbox = mail
        inbox[30] = big("inbox")
        let server = try await FakeIMAP(inbox)
        let sent = big("sent", "Someone <alias@other.example>")
        server.sent = [1: sent]
        server.archive = [
            1: big("one"), 2: big("two", kb: 1500), 3: sent, 4: big("me", "Me <ME@example.com>"), 5: big(nil), 6: big("inbox"),
            7: big("doc"), 8: big("small", kb: 200), 9: big("kept", "Kept <a@kept.example>"), 10: big("inline"),
        ]
        server.structures[7] = #"("application" "pdf" ("name" "Lease.PDF"))"#
        // Not named in the structure: only the last look before the delete sees it
        server.archive[10] = "From: a@b.example\r\nSubject: Hidden\r\nMessage-ID: <h@x>\r\nContent-Type: application/pdf; name=\"a.pdf\"\r\nContent-Disposition: attachment; filename=\"a.pdf\"\r\n\r\n" + String(repeating: "a", count: 1_100_000)
        let s = try service(server)
        s.config.whitelist = ["kept.example"]
        try await scan(s, 10)
        let inboxCount = server.inbox.count
        await s.loadStorage()
        #expect(Set(s.board.biggest.map(\.id)) == ["archive-2", "archive-1", "30", "archive-10"] && s.board.biggest[0].id == "archive-2")
        #expect(try await s.read(s.board.biggest.first { $0.id == "archive-1" }!).subject == "Photos one")
        #expect(server.seen("SELECT").isEmpty)  // listing and reading change nothing

        try s.deleteBiggest(["archive-1", "archive-10", "30"])
        await s.wait()
        let a = s.actions[0]
        #expect(a.error == nil && a.held == ["archive-10"] && a.moved.count == 2)
        #expect(server.archive[1] == nil && server.archive[10] != nil && server.inbox.count == inboxCount - 1 && server.trash.count == 2)
        #expect(s.board.biggest.map(\.id) == ["archive-2"])

        try s.undo(a.id)
        await s.wait()
        #expect(s.actions[0].undone && s.actions[0].error == nil && server.trash.isEmpty)
        #expect(server.inbox.count == inboxCount && server.archive.values.contains { $0.contains("Photos one") })
        #expect(!server.inbox.values.contains { $0.contains("Photos one") })
        #expect(s.board.biggest.count(where: \.isArchived) == 3)

        // Without MOVE nothing archived is touched
        server.move = false
        await s.hands?.close()
        try s.deleteBiggest(["archive-2"])
        await s.wait()
        #expect(s.actions[1].error != nil && server.archive[2] != nil && server.trash.isEmpty)
    }

    @Test func clutterGoesInPartsAndLeavesPapersAndPeople() async throws {
        func look(_ from: String, _ subject: String, _ reason: String = "ai_classified") -> Bool {
            ReviewItem(ReportRow(uid: "1", operation: "delete", reason: reason, date: .distantPast, sender: from, subject: subject), page: 1, now: Date()).deservesALook
        }
        for (from, subject) in [
            ("ann@pacbell.net", "20 parties"), ("noreply@clinic.example", "Thank you for your payment!"), ("a@school.k12.ca.us", "Hello"),
            ("x@shop.example", "Pizza Receipt"), ("x@law.example", "Smith v. Jones, Inc."), ("x@bank.example", "Your statement is ready"),
            ("x@flowers.example", "Here's your order confirmation"),
        ] { #expect(look(from, subject)) }
        #expect(look("x@shop.example", "Account Alert.", "expired") && !look("x@shop.example", "Your verification code", "expired"))
        #expect(!look("news@shop.example", "Today's Deals: 40% off") && !look("digest@usps.gov", "Informed Delivery Daily Digest", "expired"))

        let n = 1200
        var mail = Dictionary(uniqueKeysWithValues: (1...n).map { ($0, message("Your verification code")) })
        mail[n + 1] = message("Your verification code", from: "Ann <ann@pacbell.net>")
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        s.stoppedAfter = 365 * 86400
        try await scan(s, n + 1)
        #expect(s.dashboard.clutter.count == n)
        try s.clearClutter()
        #expect(s.clearing.count == n - 500)
        while s.actions.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        s.stopClearing()
        await s.wait()
        #expect(server.trash.count == 1000 && s.clearing.isEmpty && s.dashboard.clutter.count == 200)
        // One part is undone alone, and isn't offered again
        try s.undo(try #require(s.lastAction?.id))
        await s.wait()
        #expect(server.trash.count == 500 && s.dashboard.clutter.count == 200)
        try s.clearClutter()
        await s.wait()
        #expect(server.trash.count == 700 && server.inbox.values.contains { $0.contains("pacbell") } && s.unsubscribed.isEmpty)
    }

    @Test func clearingOutlastsServerTrouble() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...620).map { ($0, message("Your verification code")) }))
        server.moveBatch = 10
        let s = try service(server)
        s.stoppedAfter = 365 * 86400
        s.moveDelays = [.milliseconds(5)]
        s.retryDelays = [.milliseconds(5)]
        try await scan(s, 620)
        // Down for a moment, within a part: the part carries on
        server.trouble = ["UID FETCH": 11]
        try s.clearClutter()
        await s.wait()
        while !s.clearing.isEmpty || !server.inbox.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await s.wait()
        #expect(server.trash.count == 620 && s.actions.count == 2 && s.actions.allSatisfy { $0.error == nil })
    }

    @Test func clearingTriesWhatFailedAgainThenGivesUp() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...620).map { ($0, message("Your verification code")) }))
        server.moveBatch = 10
        let s = try service(server)
        s.stoppedAfter = 365 * 86400
        s.moveDelays = []
        s.retryDelays = [.milliseconds(5)]
        try await scan(s, 620)
        server.unreadable = [7]
        server.trouble = ["UID FETCH": 40]  // several parts fail outright
        try s.clearClutter()
        while !s.clearing.isEmpty || s.moving != nil || !s.ops.isEmpty || server.inbox.count > 1 || s.clearingFailures < 10 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(Array(server.inbox.keys) == [7] && server.trash.count == 619 && s.clearingTried.isEmpty)
    }

    @Test func unreadableDatesUseTheArrivalDate() async throws {
        let undated = message("Notes").replacingOccurrences(of: "Mon, 6 Jan 2020 10:00:00 +0000", with: "soon")
        let future = message("Notes").replacingOccurrences(of: "6 Jan 2020", with: "6 Jan 2090")
        let server = try await FakeIMAP([1: undated, 2: future, 3: message("Notes"), 4: undated])
        for u in 1...4 { server.received[u] = "05-Mar-2021 10:00:00 +0000" }
        server.received[3] = "01-Feb-2021 10:00:00 +0000"  // the first week of the graph isn't drawn
        let arrived = try #require(ISO8601DateFormatter().date(from: "2021-03-05T10:00:00Z"))
        let s = try service(server)
        try await scan(s, 4)
        #expect(s.items["1"]?.row.date == arrived && s.items["2"]?.row.date == arrived && s.items["4"]?.row.date == arrived)
        #expect(s.items["3"]!.row.date < arrived)

        // As an older version recorded them; 4 has since been deleted
        try s.editLines(1, "report.jsonl") { row in
            var row = row
            if row.uid != "3" { row.date = Date() }
            return row
        }
        s.load(1)
        server.inbox[4] = nil
        s.items["4"] = nil
        await s.loadStorage()
        #expect(s.items["1"]?.row.date == arrived && s.items["2"]?.row.date == arrived)
        #expect(s.rows(1).first { $0.uid == "1" }?.date == arrived)
        // The deleted one's date is unknown, so it isn't drawn as arriving today
        let later = Date() + 2 * 86400
        s.storage?.asked = later
        s.state.batches[0].remainingAfter = 1
        #expect(try #require(await s.incomingRate()).days.reduce(0) { $0 + $1.arrived } == 2)
    }

    @Test func archiveListingOutlastsServerTrouble() async throws {
        let big = "From: A <a@b.example>\r\nSubject: Photos\r\nMessage-ID: <p@x>\r\n\r\n" + String(repeating: "a", count: 1_100_000)
        for (faults, listed) in [(2, true), (100, false)] {
            let server = try await FakeIMAP(mail)
            server.sent = [1: message("Sent")]
            server.archive = [1: big]
            let s = try service(server)
            s.retryDelays = [.milliseconds(5)]
            server.trouble = ["UID FETCH 1:* (UID RFC822.SIZE)": faults]
            await s.loadStorage()
            #expect((s.storage?.archive?.items.count == 1) == listed && (s.storage?.archiveNote == nil) == listed)
            #expect(s.storage?.archiveNote?.contains("SERVERBUG") != true)
            guard listed else { continue }
            // The total counts archived emails too, and forgets those put back
            try await scan(s)
            #expect(s.trashed == 0)
            try s.deleteBiggest(["archive-1"])
            await s.wait()
            try s.decide(shop, .suggested)
            await s.wait()
            #expect(server.trash.count > 1 && s.trashed == server.trash.count)
            try s.undo(try #require(s.lastAction?.id))
            await s.wait()
            #expect(s.trashed == server.trash.count)
        }
    }

    @Test func scansNewestFirstAroundOlderPages() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (21...100).map { ($0, message("Notes")) }))
        let s = try service(server)
        // A page from when scans ran oldest first
        s.state.batches = [Batch(id: 1, firstUID: 21, lastUID: 30, size: 10, status: .done)]
        s.state.batches[0].remainingAfter = 70
        try await scan(s, 10)
        #expect(s.pages.map(\.firstUID) == [21, 91] && s.pages.map(\.lastUID) == [30, 100] && s.unscanned == 60)
        #expect(server.seen("UID FETCH").first?.contains("FETCH 100,99,") == true)
        server.inbox[101] = message("New")
        try await scan(s, 41)
        #expect(s.pages.map(\.firstUID) == [21, 51, 91] && s.unscanned == 20)
        try await scan(s, 100)
        #expect(s.unscanned == 0 && s.scanned == 81 && s.pages.map(\.size).reduce(0, +) == 81)
        try await scan(s, 5)
        #expect(s.scanned == 81)  // nothing is scanned twice
    }

    @Test func graphNeedsNoScan() async throws {
        #expect(Mailbox.received(#"* 1 FETCH (UID 5 INTERNALDATE " 1-Mar-2024 00:30:05 +0130")"#) == ISO8601DateFormatter().date(from: "2024-02-29T23:00:05Z"))
        #expect(Mailbox.received(#"INTERNALDATE "31-Dec-1999 23:59:59 -0800""#) == ISO8601DateFormatter().date(from: "2000-01-01T07:59:59Z"))
        #expect(Mailbox.received("UID 5") == nil)
        let server = try await FakeIMAP(mail)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        for (i, u) in mail.keys.sorted().enumerated() { server.received[u] = f.string(from: Date() - Double(20 - 3 * i) * 86400) }
        let s = try service(server)
        #expect(await s.incomingRate() == nil)
        await s.loadStorage()
        func sums() async throws -> [Int] {
            let days = try #require(await s.incomingRate()).days
            return [days.reduce(0) { $0 + $1.arrived }, days.reduce(0) { $0 + $1.stayed }, days.reduce(0) { $0 + $1.decided }]
        }
        #expect(try await sums() == [4, 4, 4])  // the first 6 days only feed the average
        #expect(s.pages.isEmpty && server.seen("BODY").isEmpty)
        // A page still being scanned has a report, but nothing was deleted
        let dir = s.files.batch(1)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rows = mail.keys.map { #"{"uid":"\#($0)","operation":"delete","reason":"ai_classified","date":"2026-01-01T00:00:00Z","sender":"A <a@x.example>","subject":"Hi"}"# + "\n" }.joined()
        try Data(rows.utf8).write(to: dir.appending(path: "report.jsonl"))
        s.state.batches = [Batch(id: 1, firstUID: 11, lastUID: 16, size: 6, status: .dryRun)]
        #expect(try await sums() == [4, 4, 4])
        // It does see that report: finished without its emails, they'd be gone
        s.state.batches[0].status = .ready
        #expect(try await sums() == [4, 0, 0])
        s.state.batches = []
        try FileManager.default.removeItem(at: dir)
        // Deleted emails still arrived, and undone ones aren't counted twice
        try await scan(s)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(try await sums() == [4, 1, 1])
        try s.undo(1)
        await s.wait()
        #expect(try await sums() == [4, 4, 4])
    }

    @Test func waitsBeforeTouchingTheServer() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        s.cooldown = 0.8
        let all = server.inbox.count
        try s.decide(shop, .suggested)
        let first = s.actions[0].id
        let due = try #require(s.due(first))
        #expect(s.isCooling && s.queued(first) > 0 && group(s, shop) == nil && server.inbox.count == all)
        try await Task.sleep(for: .milliseconds(400))
        // Another decision has its own wait, and doesn't hold up the first
        let other = s.board.senders[0]
        try s.decide(other.address, .everything)
        #expect(s.isCooling && s.due(first) == due && server.inbox.count == all)
        while s.actions[0].moved.isEmpty || s.moving != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(Date() >= due && s.queued(2) == other.items.count && s.actions[1].moved.isEmpty)
        // Undone before it began: nothing had to be brought back
        try s.undo(2)
        #expect(s.queued(2) == 0 && s.actions[1].undone && !s.undoWorks)
        await s.wait()
        #expect(!s.isCooling && s.nextMove == nil && server.inbox.count == all - s.actions[0].moved.count)
        // Bringing emails back doesn't wait
        s.cooldown = 30
        try s.undo(first)
        await s.wait()
        #expect(server.inbox.count == all && s.undoWorks)
    }

    @Test func dashboardOffersWhatIsWorthDoing() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 3)
        try s.decide(shop, .suggested)
        await s.wait()
        try await scan(s, 3)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        server.received[13] = f.string(from: Date() - 86400)
        s.items["13"]!.row.date = Date() - 86400
        s.items["12"]!.isNotice = true
        s.refresh()
        var d = s.dashboard
        #expect(d.waiting == 2 && abs(d.waitingPerDay - 1.0 / 30) < 1e-9 && d.clutter.map(\.id) == ["12"] && !d.loudestMatter)

        #expect(s.board.biggest.isEmpty)
        await s.loadStorage()
        #expect(s.storage?.limit == 15 << 30 && s.size([s.items["12"]!]) == mail[12]!.utf8.count && s.board.biggest.isEmpty)
        s.storage!.sizes["15"] = 5_000_000
        s.storage!.sizes["11"] = 9_000_000  // already on its way out
        s.refresh()
        #expect(s.board.biggest.map(\.id) == ["15"])
        try s.deleteBiggest(["15"])
        try s.clearClutter()
        await s.wait()
        d = s.dashboard
        #expect(server.inbox.keys.sorted() == [11, 13] && d.clutter.isEmpty && s.board.biggest.isEmpty && s.unsubscribed.isEmpty)
    }

    @Test func yourKeepListsStopEveryDelete() async throws {
        let mail = [
            1: message("Hello", from: "Firm <a@mail.firm.example>"), 2: message("Hello", body: "About Case 12-345, as agreed"),
            3: message("CASE 12-345"), 4: message("Hello"),
        ]
        let server = try await FakeIMAP(mail)
        let home = newHome()
        let s = try service(server, home: home)
        try await scan(s, 4)
        s.config.whitelist = ["firm.example"]
        s.config.keywords = ["case 12-345"]
        for a in Set(s.items.values.map(\.address)) { try s.decide(a, .everything) }
        await s.wait()
        #expect(server.inbox.keys.sorted() == [1, 2, 3] && s.trashed == 1)

        // Quit before the count was saved: it's put right on opening
        for i in s.state.batches.indices { s.state.batches[i].deleted = 0 }
        try JSON.encoder().encode(s.state).write(to: AccountFiles(home: home, email: "me@example.com").state)
        #expect(try service(server, home: home).trashed == 1)
    }

    @Test func questsFollowTheMail() async throws {
        #expect(Quest(done: 0, left: 0).isComplete && Quest(done: 0, left: 5).level == 0)
        #expect(Quest(done: 999, left: 1).level == 3 && Quest(done: 1, left: 0).level == 4 && Quest(done: 1, left: 0.4, enough: 0.5).progress == 1)
        #expect([0, 100, 249, 18_210, 99_999].map(Quest.milestone) == [100, 250, 250, 25_000, 100_000])

        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        for id in ["11", "13"] { s.items[id]!.isNotice = true }
        s.refresh()
        let d = s.dashboard
        #expect(d.space == nil && d.search == Quest(done: 4, left: 2) && d.junk(trashed: 6).progress == 0.75)
        await s.loadStorage()
        #expect(s.dashboard.space.map { $0.left > 0 && $0.done > $0.left } == true)
        // Keeping them settles it too
        try s.decideNotices(shown: s.board.notices, picked: [])
        #expect(s.dashboard.search.isComplete && s.dashboard.junk(trashed: 0).isComplete && server.inbox.count == 6)
        let days = [IncomingRate.Day(date: Date(), arrived: 8, stayed: 2)]
        #expect(s.dashboard.quiet(IncomingRate(days: days)).done == 6)
    }

    @Test func judgesOldSendersAsAWhole() async throws {
        func group(_ from: String, _ subjects: [String], op: String = "keep", reason: String = "ai_classified") -> [ReviewItem] {
            ReviewItem.build(subjects.enumerated().map {
                ReportRow(uid: "\($0)", operation: op, reason: reason, date: Date(timeIntervalSince1970: 1.4e9), sender: from, subject: $1)
            }, page: 1)
        }
        func bulk(_ from: String, _ subjects: [String], op: String = "keep", reason: String = "ai_classified") -> Bool {
            let g = group(from, subjects, op: op, reason: reason)
            return ReviewItem.isBulk(g[0].address, g)
        }
        let posts = ["Ann is on the site", "Bob has a birthday", "What you missed"]
        #expect(bulk("notification+x@facebookmail.com", posts) && !bulk("updates@club.example", posts))
        #expect(bulk("news@shop.example", ["50% off", "Big sale", "Hello"]) && bulk("news@club.example", posts, op: "delete"))
        #expect(!bulk("ann.lee@shop.example", ["50% off", "Big sale"]) && !bulk("news.fan@aol.com", ["50% off"]))
        #expect(!bulk("alerts@bank.example", ["Your statement", "Free transfer sale"]))
        #expect(!bulk("news@shop.example", ["50% off"], reason: "whitelist"))
        #expect(!group("notify@linkedin.com", ["Ann sent you a message"])[0].isRoutine)

        // A sender with 20 old emails, one of which matters
        var mail: [Int: String] = [:]
        for n in 1...19 { mail[n] = message("Ann commented on post \(n)", from: "Site <notify@site.example>") }
        mail[20] = message("Your receipt", from: "Site <notify@site.example>")
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 20)
        for id in s.items.keys {
            s.items[id]!.row.operation = "keep"
            s.items[id]!.row.reason = "ai_classified"
        }
        s.stoppedAfter = -1e9
        s.refresh()
        let g = try #require(s.board.old.first)
        #expect(s.board.old.count == 1 && g.isBulk && g.items.count == 20 && g.suggested.count == 19 && !g.suggested.contains("20"))
        #expect(s.dashboard.oldBulk == 1 && s.dashboard.oldEmails == 19)
        // Cut short: what you picked is still waiting, and nothing else is
        s.cooldown = 3600
        try s.decide(g.address, .suggested, picked: g.suggested)
        s.inFlight = []
        s.refresh()
        #expect(s.board.old.isEmpty && Set(s.board.waiting.map(\.id)) == g.suggested)
        try s.undo(s.lastAction!.id)
        #expect(s.board.waiting.isEmpty && s.board.old.first?.suggested == g.suggested && server.inbox.count == 20)
    }

    @Test func gathersOldNoticesOnly() async throws {
        let f = ISO8601DateFormatter()
        func item(_ subject: String, days: Double = 60, reason: String = "ai_classified") throws -> ReviewItem {
            let date = f.string(from: Date() - days * 86400)
            let json = #"{"uid":"1","operation":"keep","reason":"\#(reason)","date":"\#(date)","sender":"A <a@x.example>","subject":"\#(subject)"}"#
            return ReviewItem.build([try JSON.decoder.decode(ReportRow.self, from: Data(json.utf8))], page: 1)[0]
        }
        for yes in ["Shipped: 1 Kitchen item", "Delivered 9 items: Eggs", "Your credit card statement is ready", "Your order has shipped!", "Notification: Flight @ Fri Sep 18"] {
            #expect(try item(yes).isNotice, "\(yes)")
        }
        for no in ["Ordered 3 items: Lights", "Your refund is on hold", "Personal statement draft", "Mom - small update", "Payment is due"] {
            #expect(try !item(no).isNotice, "\(no)")
        }
        #expect(try !item("Your order has shipped!", reason: "attachment").isNotice)

        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        for (id, subject, days) in [("12", "Shipped: 1 item", 60.0), ("15", "Delivered: 1 item", 5)] {
            s.items[id]!.row.subject = subject
            s.items[id]!.row.date = Date() - days * 86400
            s.items[id]!.isNotice = true
        }
        s.refresh()
        #expect(s.board.notices.map(\.id) == ["12"])
        try s.decideNotices(shown: s.board.notices, picked: [])
        await s.wait()
        #expect(s.board.notices.isEmpty && server.inbox.count == 6)
    }

    @Test func keepIsRememberedAndUndoable() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 3)
        try s.decide(shop, .keep)
        try await scan(s, 3)
        #expect(s.board.suggestions == 0 && s.board.waiting.isEmpty && s.pages.map(\.status) == [.done, .done])
        try s.undo(1)
        #expect(group(s, shop)?.suggested == ["14", "16"])
        #expect(server.inbox.count == 6 && server.seen("SELECT").isEmpty)
    }

    @Test func oneOffsDecideNothingForLater() async throws {
        let server = try await FakeIMAP([
            1: message("Your login code", from: "a@a.example"), 2: message("Your login code", from: "b@b.example"),
            3: message("Your login code", from: "a@a.example"),
        ])
        let s = try service(server)
        try await scan(s, 2)
        #expect(s.board.oneOffs.count == 2)
        try s.decideOneOffs(shown: s.board.oneOffs, picked: ["3"])
        await s.wait()
        #expect(server.inbox.keys.sorted() == [1, 2] && s.pages[0].status == .done && s.board.oneOffs.isEmpty)
        try await scan(s, 1)
        #expect(s.board.oneOffs.map(\.id) == ["1"])
    }

    @Test func failedCopyToTrashDeletesNothing() async throws {
        let server = try await FakeIMAP(mail)
        server.refuseCopy = true
        let s = try service(server)
        try await scan(s)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(server.inbox.count == 6 && server.seen("STORE").isEmpty)
        #expect(s.actions[0].error != nil && s.pages[0].status == .ready && s.board.waiting.count == 4)
        // Trying again works
        server.refuseCopy = false
        try s.applyEarlierDecisions()
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 15] && s.board.waiting.isEmpty)
    }

    @Test func refusesPlainExpungeAndRenumberedInbox() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        server.validity = 8
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(s.actions[0].error != nil && server.inbox.count == 6)
        let other = try await FakeIMAP(mail)
        other.uidplus = false
        let t = try service(other)
        try await scan(t)
        try t.decide(shop, .suggested)
        await t.wait()
        #expect(t.actions[0].error != nil && other.inbox.count == 6 && other.seen("EXPUNGE").isEmpty)
    }

    @Test func keepsAnEmailThatIsNoLongerTheOneReviewed() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        server.inbox[11] = message("Your lease")
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(server.inbox.keys.sorted() == [11, 12, 15] && s.actions[0].held == ["11"])
    }

    @Test func undoReportsWhatIsNoLongerInTrash() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s)
        try s.decide(shop, .suggested)
        await s.wait()
        server.trash[501] = nil
        try s.undo(1)
        await s.wait()
        #expect(server.inbox.count == 5 && !s.actions[0].undone && s.actions[0].moved.count == 1)
        #expect(s.actions[0].error?.contains("1 emails") == true && !s.undoWorks)
    }

    @Test func survivesADroppedConnectionAndReadsBodies() async throws {
        let server = try await FakeIMAP(mail)
        server.dropFetches = 1
        let s = try service(server)
        try await scan(s)
        let item = try #require(group(s, shop)?.items.first { $0.id == "15" })
        #expect(try await s.read(item).body.contains("Hello"))
        server.inbox[15] = message("Something else")
        await #expect(throws: ReaperError.self) { try await s.read(item) }
        #expect(server.seen("SELECT").isEmpty)
    }

    @Test func pagesFinishOnlyWhenEverythingIsDecided() async throws {
        let server = try await FakeIMAP([
            1: message("Your login code"), 2: message("Your login code"), 3: message("Your login code", from: "b@b.example"),
        ])
        let s = try service(server)
        try await scan(s, 3)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(s.pages[0].status == .ready)
        try s.decide("b@b.example", .keep)
        #expect(s.pages[0].status == .done)
    }

    @Test func backgroundScanWorksThroughEverythingAndDeletesNothing() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        s.chunk = 2
        s.resumeScanning()  // never started: waits to be asked
        #expect(s.job == nil)
        try s.startScanning()
        await s.wait()
        #expect(s.pages.map(\.size) == [2, 2, 2] && s.unscanned == 0 && s.board.suggestions == 4)
        #expect(s.job?.failed == false && s.state.batches.count == 3)
        #expect(server.inbox.count == 6 && server.seen("SELECT").isEmpty)
        // Later, only new mail is scanned
        server.inbox[20] = message("Your login code")
        s.resumeScanning()
        await s.wait()
        #expect(s.pages.count == 4 && s.board.suggestions == 5)
    }

    @Test func backgroundScanRetriesLostConnectionsButNotRealFailures() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        s.retryDelays = [.milliseconds(10)]
        server.dropFetches = 5  // more than the connection's own retry covers
        try s.startScanning()
        await s.wait()
        #expect(s.job?.failed == false && s.unscanned == 0 && s.scanned == 6)
        server.inbox[20] = message("Hi")
        server.validity = 8
        s.resumeScanning()
        await s.wait()
        #expect(s.job?.failed == true && s.scanned == 6)
    }

    @Test func pausingLastsAndDecidingWorksMeanwhile() async throws {
        let server = try await FakeIMAP(mail)
        let home = newHome()
        let s = try service(server, home: home)
        try await scan(s, 3)
        s.retryDelays = [.seconds(60)]
        server.dropFetches = 2
        try s.startScanning()
        while s.job?.message.contains("Trying again") != true { try await Task.sleep(for: .milliseconds(5)) }
        try s.decide(shop, .suggested)
        while s.moving != nil || !s.board.waiting.isEmpty || server.inbox.count > 4 { try await Task.sleep(for: .milliseconds(5)) }
        s.stop()
        await s.wait()
        #expect(s.job?.message == "Paused" && s.unscanned == 3 && server.inbox.count == 4)
        let again = try service(server, home: home)
        again.resumeScanning()
        #expect(again.job == nil)
        try again.startScanning()
        await again.wait()
        #expect(again.unscanned == 0 && Set(again.board.waiting.map(\.id)) == ["11", "13"])
    }

    @Test func claudeNeverScansByItself() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try await scan(s, 3)
        s.config.plan = .claude
        s.resumeScanning()
        #expect(s.job?.running == false && server.seen("EXAMINE").count == 2)
    }

    /// A full-size inbox must open and take decisions without a noticeable wait.
    @Test func staysQuickWithManyEmails() throws {
        let home = newHome()
        let files = AccountFiles(home: home, email: "me@example.com")
        try FileManager.default.createDirectory(at: files.batch(1), withIntermediateDirectories: true)
        var lines = Data()
        for i in 1...27_000 {
            let row = ReportRow(
                uid: "\(i)", operation: i % 3 == 0 ? "delete" : "keep", reason: "ai_classified", date: Date(timeIntervalSince1970: Double(i) * 10_000),
                sender: "Sender \(i % 4000) <news\(i % 4000)@shop\(i % 900).example>", subject: "Your weekly offer number \(i) is here")
            lines += try JSON.encoder().encode(row) + [0x0A]
        }
        try lines.write(to: files.batch(1).appending(path: "report.jsonl"))
        var state = ReviewState(email: "me@example.com")
        state.batches = [Batch(id: 1, firstUID: 1, lastUID: 27_000, size: 27_000, status: .ready)]
        try JSON.encoder().encode(state).write(to: files.state)
        let clock = ContinuousClock()
        var s: ReviewService!
        let open = try clock.measure {
            s = try ReviewService(email: "me@example.com", home: home, claudeKey: { nil }) { throw ReaperError("offline") }
        }
        let decide = try clock.measure { try s.decide(s.board.senders[0].address, .keep) }
        print("TIMING open \(open) decide \(decide)")
        #expect(s.board.suggestions + s.board.stopped.count > 8000)
    }

    @Test func appPasswordSignsInScansDeletesAndUndoes() async throws {
        #expect(Provider(email: "me@AOL.com") == .aol && Provider.aol.usesAppPassword && !Provider.gmail.usesAppPassword)
        let server = try await FakeIMAP(mail)
        server.password = "token"  // what the test mailbox sends
        server.marksTrash = false
        let host = MailServer(host: "127.0.0.1", port: server.port, tls: false, password: true)
        #expect(try await Accounts.verified("me@example.com", " to ken\n", at: host) == "token")
        do {
            _ = try await Accounts.verified("me@example.com", "wrong", at: host)
            Issue.record("accepted a wrong password")
        } catch {
            #expect(error.localizedDescription.contains("app password") && !error.localizedDescription.contains("wrong"))
        }
        let s = try service(server)
        try await scan(s)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(server.inbox.count == 2)
        try s.undo(1)
        await s.wait()
        #expect(server.inbox.count == 6 && s.undoWorks)
    }

    private final class Sent: @unchecked Sendable {
        let lock = NSLock()
        var links: [String] = []
        var answer = "200"
    }

    /// Two senders with one-click links: four codes from the shop, one from a debt collector.
    private func oneClick(_ sent: Sent, home: URL? = nil) async throws -> (FakeIMAP, ReviewService) {
        let header = "\r\nList-Unsubscribe-Post: List-Unsubscribe=One-Click\r\nContent-Type"
        var mail = mail.mapValues { $0.replacingOccurrences(of: "\r\nContent-Type", with: header) }
        mail[15] = nil
        mail[17] = message("Your login code", from: "Acme Debt <a@acme.example>").replacingOccurrences(of: "\r\nContent-Type", with: header)
        let server = try await FakeIMAP(mail)
        let s = try service(server, home: home)
        s.grace = .zero
        // Holds the server too, which a test may not
        s.unsubscriber = { [server] link in withExtendedLifetime(server) { sent.lock.withLock { sent.links.append(link); return sent.answer } } }
        try await scan(s)
        return (server, s)
    }
    private func state(_ s: ReviewService, _ address: String) -> UnsubscribeState? {
        s.unsubscribeSenders().first { $0.address == address }?.state
    }

    @Test func deletingUnsubscribesAndRemembersTheResult() async throws {
        let (sent, home) = (Sent(), newHome())
        let (server, s) = try await oneClick(sent, home: home)
        #expect(sent.links.isEmpty)
        try s.decide(shop, .suggested)
        try s.decide("a@acme.example", .suggested)
        await s.wait()
        #expect(sent.links == ["https://shop.example/u"] && state(s, shop) == .done)
        #expect(state(s, "a@acme.example") == .held("Could be a debt, safety or government notice"))
        #expect(s.unsubscribeNote(s.actions[0]) == "Unsubscribed" && s.unsubscribeNote(s.actions[1]) == nil)
        #expect(state(try service(server, home: home), shop) == .done)
        // Held ones still go when you ask
        s.unsubscribe(s.unsubscribeSenders().filter { $0.address == "a@acme.example" })
        #expect(state(s, "a@acme.example") == .sending)
        await s.wait()
        #expect(sent.links.count == 2 && state(s, "a@acme.example") == .done)
    }

    @Test func undoOrTheSwitchPreventsUnsubscribing() async throws {
        let sent = Sent()
        let (server, s) = try await oneClick(sent)
        s.grace = .milliseconds(600)
        try s.decide(shop, .suggested)
        while s.unsubscribing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.trash.count == 4)
        try s.undo(1)
        await s.wait()
        #expect(sent.links.isEmpty && s.unsubscribed.isEmpty && s.unsubscribing.isEmpty && server.inbox.count == 6)
        s.unsubscribesByItself = false
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(sent.links.isEmpty && state(s, shop) == .ready)
    }

    @Test func failedUnsubscribeIsShownAndCanBeRetried() async throws {
        let sent = Sent()
        sent.answer = "403"
        let (_, s) = try await oneClick(sent)
        try s.decide(shop, .suggested)
        await s.wait()
        #expect(state(s, shop) == .failed("Their website refused. Try their page."))
        #expect(s.unsubscribeNote(s.actions[0]) == "Couldn't unsubscribe")
        sent.answer = "202"
        s.unsubscribe(s.unsubscribeSenders())
        await s.wait()
        #expect(state(s, shop) == .done)
    }

    @Test func sendersWithOtherMailAreHeldBack() async throws {
        let sent = Sent()
        let (_, s) = try await oneClick(sent)
        try s.decide(shop, .suggested, picked: ["11", "13"])  // two stay
        await s.wait()
        #expect(sent.links.isEmpty && state(s, shop) == .held("Also sends mail worth keeping"))
    }

    @Test func sendsTheUnsubscribeEmailOnlyWhenAsked() async throws {
        let smtp = try await FakeSMTP()
        let server = try await FakeIMAP(mail.mapValues {
            $0.replacingOccurrences(of: "<https://shop.example/u>", with: "<mailto:out@shop.example?subject=Stop%20%C3%A9&cc=x@y.example&body=a%0D%0A.%0D%0Ab>")
        })
        server.smtp = SMTPServer(host: "127.0.0.1", port: smtp.port, security: .none)
        let home = newHome()
        let s = try service(server, home: home)
        try await scan(s)
        try s.decide(shop, .everything)
        await s.wait()
        #expect(state(s, shop) == .manual && smtp.lines.isEmpty && !s.sendsWithoutAsking)

        let sender = try #require(s.unsubscribeSenders().first { $0.address == shop })
        s.takesMail = { $0 == "shop.example" ? false : nil }
        #expect(await s.startUnsubscribeEmail(sender) == false)
        #expect(state(s, shop) == .failed("Couldn't send the email. shop.example no longer takes email."))
        s.takesMail = { _ in nil }
        #expect(await s.startUnsubscribeEmail(sender))
        s.sendsWithoutAsking = true
        #expect(await s.startUnsubscribeEmail(sender))  // "out@" may be a person
        s.sendsWithoutAsking = false
        await s.wait()
        #expect(smtp.lines.isEmpty)

        s.stoppedAfter = 365 * 86400  // an address from an old email isn't tried
        #expect(await s.startUnsubscribeEmail(sender) == false)
        s.stoppedAfter = .infinity
        #expect(smtp.lines.isEmpty)

        smtp.refuse = "AUTH"
        s.sendUnsubscribeEmail(sender)
        #expect(state(s, shop) == .sending)
        await s.wait()
        #expect(state(s, shop) == .failed("Couldn't send the email. The mail server rejected the sign-in. Sign in again in Settings."))
        smtp.refuse = "RCPT"
        s.sendUnsubscribeEmail(sender)
        await s.wait()
        #expect(state(s, shop) == .failed("Couldn't send the email. The mail server refused it: No such mailbox"))
        #expect(!smtp.lines.contains("DATA"))

        smtp.refuse = nil
        s.sendUnsubscribeEmail(sender)
        await s.wait()
        #expect(state(s, shop) == .emailed && s.unsubscribeNote(s.actions[0]) == "Asked to unsubscribe")
        let sent = smtp.lines
        let auth = Data("user=me@example.com\u{1}auth=Bearer token\u{1}\u{1}".utf8).base64EncodedString()
        #expect(sent.contains("AUTH XOAUTH2 \(auth)") && sent.contains("MAIL FROM:<me@example.com>"))
        #expect(sent.filter { $0.hasPrefix("RCPT") }.allSatisfy { $0 == "RCPT TO:<out@shop.example>" })
        #expect(sent.contains("To: <out@shop.example>") && sent.contains("Subject: =?utf-8?B?\(Data("Stop é".utf8).base64EncodedString())?="))
        #expect(sent.contains(Data("a\r\n.\r\nb".utf8).base64EncodedString()))
        #expect(!sent.contains { $0.contains("y.example") })
        #expect(state(try service(server, home: home), shop) == .emailed)
    }

    @Test func readsOnlyPlainUnsubscribeAddresses() {
        #expect(UnsubscribeEmail("mailto:a+b@x.example") != nil)
        #expect(UnsubscribeEmail("mailto:a@x.example")?.subject == "unsubscribe")
        for bad in ["mailto:a@x.example,b@y.example", "mailto:a@x.example%0D%0ARCPT%20TO:b", "mailto:a%3E@x.example", "mailto:a@x.example?subject=hi%0D%0ABcc:%20b@y.example",
            "mailto:a@x.example%0A", "https://x.example/a@b"] {
            #expect(UnsubscribeEmail(bad) == nil, "\(bad)")
        }
        let long = UnsubscribeEmail("mailto:a@x.example?subject=" + String(repeating: "x", count: 1900))!.message(from: "me@example.com")
        #expect(long.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count < 998 })
    }

    @Test func knowsAutomaticAddresses() {
        func person(_ to: String, _ sender: String = "news@x.example") -> Bool { UnsubscribeEmail("mailto:" + to)!.mayReachAPerson(sender: sender) }
        for to in ["ccm-request@lists.example", "leave-fc3f1679706c@x.example", "spamproc-p04@us.fbl.en25.com", "rm-0bf4yzqxbfp5162auey3@x.example"] {
            #expect(!person(to), "\(to)")
        }
        #expect(person("jane.smith@x.example") && person("Unsubscribe@x.example", "unsubscribe@x.example"))
        #expect(UnsubscribeEmail("mailto:leave-0123456789abcdef0123456789@x.example")!.shortTo == "leave-0123456789…@x.example")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REAPER_LIVE"] != nil))
    func readsMailDomainsFromDNS() async {
        #expect(await MailDomain.takesMail("gmail.com") == true)
        #expect(await MailDomain.takesMail("example.com") == false)  // says it takes none
        #expect(await MailDomain.takesMail("no-such-domain.invalid") == false)
    }

    /// Greets the real servers without signing in, so nothing can be sent.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REAPER_LIVE"] != nil), arguments: [Provider.gmail, .outlook, .aol])
    func realServersOfferTheSignInWeUse(_ p: Provider) async throws {
        let c = SMTPConnection(p.server.smtp!)
        defer { c.close() }
        #expect(try await c.open().contains(p.usesAppPassword ? "PLAIN" : "XOAUTH2"))
    }

    @Test func oneClickNeverReachesThisMacOrItsNetwork() async {
        for link in ["https://127.0.0.1/u", "https://localhost/u", "https://192.168.1.1/u", "https://10.0.0.1/u",
            "https://169.254.169.254/u", "https://[::1]/u", "https://[::ffff:10.0.0.1]/u", "https://[fd00::1]/u"] {
            #expect(await OneClick.send(link) == "blocked: not a public address", "\(link)")
        }
        #expect(await OneClick.send("http://shop.example/u") == "bad link")
        #expect(OneClick.isPublic("8.8.8.8") == true && OneClick.isPublic("2606:4700:4700::1111") == true)
    }

    struct Fixed: LocalClassifier {
        var verdict: Verdict?
        var loads = true
        func classify(_ m: [ReaperCore.ChatMessage], model: String) async throws -> Verdict {
            if !loads { throw FatalAIError(message: "didn't load") }
            guard let verdict else { throw ReaperError("broken") }
            return verdict
        }
        func unload() async {}
    }

    @Test func aiNeedsConfidenceAndFailuresKeep() async throws {
        for (verdict, expected) in [
            (Verdict(delete: true, confidence: 0.95), 6), (Verdict(delete: true, confidence: 0.6), 4), (nil, 4),
        ] {
            let server = try await FakeIMAP(mail)
            let s = try service(server, plan: .local, local: Fixed(verdict: verdict))
            try s.scanNextPage(6)
            await s.wait()
            #expect(s.pages.first?.proposed == expected)
        }
    }

    @Test func onDeviceIsTheDefaultAndStopsIfItCannotLoad() async throws {
        let plan = Config(email: "").plan
        #expect(plan == .local)
        let server = try await FakeIMAP(mail)
        let s = try service(server, plan: plan, local: Fixed(loads: false))
        try s.scanNextPage(6)
        await s.wait()
        #expect(s.job?.failed == true && s.pages.isEmpty && server.inbox.count == 6)
    }

    @Test func fastPathLearnsFromTheAI() throws {
        var rng = SeededRandom(seed: 3)
        func answers(_ n: Int, wrong: Int = 0) -> [AILabel] {
            (0..<n).map { i in
                let promo = i % 2 == 0
                return AILabel(
                    uid: "\(i)", label: promo != (wrong > 0 && i % wrong == 0) ? .delete : .keep, confidence: 0.9, model: AIModel.local,
                    question: AILabel.question, features: ["promo": promo ? 1 : 0, "noise": Double.random(in: 0...1, using: &rng)],
                    sender: "s\(i % 97).example")
            }
        }
        #expect(FastPath.train(answers(FastPath.enough - 1)) == nil)
        #expect(FastPath.train(answers(1200, wrong: 3)) == nil)  // agrees with the AI too rarely
        let fast = try #require(FastPath.train(answers(1200)))
        let promo = Email(uid: "1", raw: Data("From: Shop <news@shop.example>\r\nSubject: Autumn picks\r\n\r\nHi".utf8))
        let notice = Email(uid: "1", raw: Data("From: Shop <news@shop.example>\r\nSubject: Notice of data breach\r\n\r\nHi".utf8))
        #expect(fast.decide(promo, ["promo": 1, "noise": 0.5])?.decision == .delete)
        #expect(fast.decide(promo, ["promo": 0, "noise": 0.5])?.decision == .keep)
        #expect(fast.decide(promo, ["promo": 1, "noise": 0.5, "sender.freemail": 1]) == nil)
        #expect(fast.decide(notice, ["promo": 1, "noise": 0.5]) == nil)
    }

    @Test func fastPathSkipsTheAIButIsAudited() async throws {
        final class Counting: LocalClassifier, @unchecked Sendable {
            var asked = 0
            func classify(_ messages: [ReaperCore.ChatMessage], model: String) async throws -> Verdict {
                asked += 1
                return Verdict(delete: false, confidence: 0.9)
            }
            func unload() async {}
        }
        let model = Counting()
        let config = Config(email: "me@example.org")
        let labels = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let sure = Combiner(
            featureNames: ["header.list_unsubscribe"], mean: [0], scale: [1], weights: [9], bias: -4, deleteThreshold: 0.9,
            keepThreshold: 0, trainedOn: 1000)
        let p = try Pipeline(
            config: config, rules: nil, combiner: nil, ai: AIDecider(config: config, cache: nil, claude: nil, local: model),
            aiLabels: labels, fast: FastPath(scorer: sure))
        func email(_ uid: String, _ more: String = "") -> Email {
            Email(uid: uid, raw: Data("From: Shop <news@shop.example>\r\nSubject: Autumn picks\r\n\(more)Date: Mon, 01 Jan 2024 00:00:00 +0000\r\n\r\nHello".utf8))
        }
        let bulk = "List-Unsubscribe: <https://shop.example/u>\r\n"
        let quick = try await p.classify(email("11", bulk))
        #expect(quick.decision == .delete && quick.reason == .fastPath && model.asked == 0)
        #expect(try await p.classify(email("12")).reason == .aiClassified && model.asked == 1)
        #expect(try await p.classify(email("20", bulk)).reason == .aiClassified && model.asked == 2)
        let kept = AILabel.latest(labels, model: AIModel.local)
        #expect(kept.map(\.uid) == ["12", "20"] && kept.map(\.weight) == [nil, 10] && kept[0].sender == "shop.example")
    }

    @Test func aiGetsHintsWithoutACombiner() async throws {
        final class Asked: LocalClassifier, @unchecked Sendable {
            var prompt = ""
            func classify(_ messages: [ReaperCore.ChatMessage], model: String) async throws -> Verdict {
                prompt = messages.last!.content
                return Verdict(delete: true, confidence: 0.9)
            }
            func unload() async {}
        }
        let asked = Asked()
        let config = Config(email: "me@example.org")
        let ai = AIDecider(config: config, cache: nil, claude: nil, local: asked)
        let p = try Pipeline(config: config, rules: nil, combiner: nil, ai: ai, aiLabels: nil)
        let raw = "From: Shop <news@shop.example>\r\nSubject: Autumn picks\r\nList-Unsubscribe: <https://shop.example/u>\r\nDate: Mon, 01 Jan 2024 00:00:00 +0000\r\n\r\nHello"
        _ = try await p.classify(Email(uid: "1", raw: Data(raw.utf8)))
        #expect(asked.prompt.contains("Automated checks: ") && asked.prompt.contains("has an unsubscribe header"))
    }

    @Test func combinerLearnsOnlyFromClaude() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        for (uid, model) in [("1", AIModel.claude), ("1", AIModel.local), ("2", AIModel.local)] {
            try JSON.append(
                AILabel(uid: uid, label: .delete, confidence: 0.95, model: model, question: AILabel.question, features: [:]),
                to: url)
        }
        #expect(AILabel.examples(url, excluding: []).count == 1)
    }

    @Test func onDeviceModelReadsOnlyTheStartOfTheBody() {
        let e = Email(uid: "1", raw: Data(message("Weekend offer", body: "zebra " + String(repeating: "word ", count: 60) + "giraffe").utf8))
        func prompt(local: Bool) -> String {
            Prompts.messages(e, signals: "has an unsubscribe link", owner: "", local: local).map(\.content).joined()
        }
        #expect(prompt(local: false).contains("giraffe") && !prompt(local: true).contains("giraffe"))
        for part in ["Weekend offer", "zebra", "has an unsubscribe link"] { #expect(prompt(local: true).contains(part)) }
    }

    @Test func onDeviceDeletesNeedToBeSurer() async throws {
        struct Says: LocalClassifier {
            var confidence: Double
            func classify(_ messages: [ReaperCore.ChatMessage], model: String) async throws -> Verdict {
                Verdict(delete: true, confidence: confidence)
            }
            func unload() async {}
        }
        for (confidence, wanted) in [(0.85, Decision.keep), (0.95, .delete)] {
            let ai = try #require(AIDecider(config: Config(email: ""), cache: nil, claude: nil, local: Says(confidence: confidence)))
            #expect(try await ai.decide(Email(uid: "1", raw: Data(message("Sale").utf8)), signals: "").decision == wanted)
        }
        #expect(AILabel.question(for: AIModel.local) != AILabel.question && AILabel.question(for: AIModel.claude) == AILabel.question)
    }

    @Test func accountChangesArentExpiredCodes() {
        func check(_ subject: String) -> Decision? {
            Expiry.check(Email(uid: "1", raw: Data(message(subject, body: "Your confirmation code: 482913").utf8)), now: Date())?.decision
        }
        #expect(check("Your code") == .delete && check("Reset your password") == .delete)
        for s in ["Your Change-of-Address Confirmation", "Your Password was Changed", "Your username has been updated"] { #expect(check(s) == nil) }
    }

    @Test func movesWaitWhenTheServerIsBusy() async throws {
        for verb in ["UID SEARCH", "UID COPY", "UID STORE", "UID EXPUNGE"] {
            let server = try await FakeIMAP(mail)
            let s = try service(server)
            s.moveDelays = [.milliseconds(5), .milliseconds(5)]
            try await scan(s)
            server.busy = [verb: 2]
            try s.decide(shop, .suggested)
            while s.moving != nil || !s.ops.isEmpty || s.mover != nil { try await Task.sleep(for: .milliseconds(5)) }
            // Each refused command went out again alone, so nothing was copied twice
            #expect(s.lastAction?.error == nil && server.inbox.count == 2 && server.trash.count == 4)
            #expect(server.busy[verb] == 0)
        }
    }

    @Test func movesStayWithinWhatTheServerTakesAtOnce() async throws {
        #expect(Provider.aol.server.moveBatch <= 15 && Provider.gmail.server.moveBatch == 50)
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...25).map { ($0, message("Your verification code")) }))
        (server.moveBatch, server.copyLimit) = (10, 15)
        let s = try service(server)
        s.moveDelays = []
        try await scan(s, 25)
        try s.decide(shop, .suggested)
        while s.moving != nil || !s.ops.isEmpty || s.mover != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.inbox.isEmpty && server.trash.count == 25 && server.seen("UID COPY").count == 3)
        // And back again
        try s.undo(try #require(s.lastAction?.id))
        while s.moving != nil || !s.ops.isEmpty || s.mover != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.inbox.count == 25)
    }

    @Test func waitingDecisionsShareBatches() async throws {
        // Nine senders with two emails each
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...18).map { ($0, message("Your verification code", from: "S <s\($0 % 9)@shop.example>")) }))
        server.moveBatch = 10
        let s = try service(server)
        s.moveDelays = [.milliseconds(600)]
        try await scan(s, 18)
        s.cooldown = 0.2
        for i in 0..<9 { try s.decide("s\(i)@shop.example", .everything) }
        server.busy = ["UID COPY": 1]  // the others become due while the first waits
        await s.wait()
        #expect(server.inbox.isEmpty && server.trash.count == 18)
        #expect(server.seen("UID COPY").count <= 4)  // one refused, the first sender or more, then the rest in tens
        #expect(s.actions.allSatisfy { $0.moved.count == 2 && $0.error == nil })
        // Undo still takes back one sender's
        s.cooldown = 30
        try s.undo(4)
        await s.wait()
        #expect(server.inbox.count == 2 && s.actions[3].undone && s.actions.filter(\.undone).count == 1)
        #expect(server.inbox.values.allSatisfy { $0.contains("s3@shop.example") })
    }

    @Test func undoWhileTheServerIsBusyLeavesTheRestAlone() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...4).map { ($0, message("Your verification code", from: "S <s\($0)@shop.example>")) }))
        server.moveBatch = 1
        let s = try service(server)
        s.moveDelays = [.milliseconds(400)]
        try await scan(s, 4)
        s.cooldown = 0.2
        for i in 1...4 { try s.decide("s\(i)@shop.example", .everything) }
        server.busy = ["UID COPY": 1]
        while s.moving?.contains("slow down") != true { try await Task.sleep(for: .milliseconds(5)) }
        try s.undo(4)
        await s.wait()
        #expect(s.actions[3].undone && s.actions[3].moved.isEmpty)
        #expect(Array(server.inbox.keys) == [4] && server.trash.count == 3)
    }

    @Test func oneUnreadableEmailStopsNoOtherSender() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...3).map { ($0, message("Your verification code", from: "S <s\($0)@shop.example>")) }))
        let s = try service(server)
        s.moveDelays = []
        try await scan(s, 3)
        s.cooldown = 0.2
        for i in 1...3 { try s.decide("s\(i)@shop.example", .everything) }
        server.unreadable = [2]
        await s.wait()
        #expect(Array(server.inbox.keys) == [2] && server.trash.count == 2)
        #expect(s.actions[1].error != nil && s.actions[1].held.isEmpty && s.actions[0].error == nil && s.actions[2].error == nil)
        #expect(s.board.waiting.map(\.id) == ["2"])  // for next time
    }

    @Test func scanWaitsOutTemporaryServerFaults() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        s.retryDelays = [.milliseconds(10)]
        server.trouble = ["UID SEARCH": 2, "UID FETCH": 8]  // a whole batch, then each email in it
        try s.startScanning()
        await s.wait()
        #expect(s.job?.failed == false && s.unscanned == 0 && s.scanned == 6)
    }

    @Test func samplesRecentEmailsReadOnly() async throws {
        let server = try await FakeIMAP(Dictionary(uniqueKeysWithValues: (1...60).map { ($0, message("Sale \($0)")) }))
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let s = try service(server, home: home)
        try s.sample(12)
        await s.wait()
        #expect(s.samples.count == 12 && Set(s.samples.map(\.uid)).count == 12)
        for verb in ["STORE", "COPY", "EXPUNGE", "SELECT"] { #expect(server.seen(verb).isEmpty) }
        #expect(try service(server, home: home).samples.map(\.uid) == s.samples.map(\.uid))
        // More than there are: takes what's left and stops
        try s.sample(100)
        await s.wait()
        #expect(s.job?.failed == false && s.samples.count == 60)

        // As many from ten years ago as from this month: picks almost only new ones
        var rng = SeededRandom(seed: 1)
        let now = Date()
        let dates = Dictionary(uniqueKeysWithValues: (0..<2000).map { ("\($0)", now - Double($0 < 1000 ? 10 : 3650) * 86400) })
        let picked = ReviewService.recent(500, of: dates, now: now, using: &rng)
        #expect(Set(picked).count == 500 && picked.filter { Int($0)! >= 1000 }.count < 5)
        // Twice as likely when 180 days newer
        let mixed = Dictionary(uniqueKeysWithValues: (0..<20000).map { ("\($0)", now - Double($0 < 10000 ? 0 : 180) * 86400) })
        let new = ReviewService.recent(1500, of: mixed, now: now, using: &rng).filter { Int($0)! < 10000 }.count
        #expect((900...1100).contains(new))
    }

    @Test func missingClaudeKeyStopsBeforeAnything() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server, plan: .claude)
        try s.scanNextPage(6)
        await s.wait()
        #expect(s.job?.failed == true && s.pages.isEmpty && s.unscanned == nil)
        #expect(server.commands.isEmpty)
    }
}

@Suite struct EngineTests {
    @Test func parsesEncodedMail() {
        let raw =
            "From: =?utf-8?q?Jos=C3=A9?= <jose@example.com>\r\nSubject: =?UTF-8?B?SGVsbG8g?=\r\n =?UTF-8?B?d29ybGQ=?=\r\nDate: Tue, 2 Jan 2024 03:04:05 -0500\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"b\"\r\n\r\n--b\r\nContent-Type: text/html; charset=iso-8859-1\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n<p>Caf=E9 &amp; <a href=\"https://www.example.com/x?a=1&copy=2\">more</a></p><style>p{}</style>\r\n--b\r\nContent-Disposition: attachment; filename=\"lease.pdf\"\r\nContent-Transfer-Encoding: base64\r\n\r\nAAAA\r\n--b--\r\n"
        let e = Email(uid: "1", raw: Data(raw.utf8))
        #expect(e.subject == "Hello world")
        #expect(e.sender == "José <jose@example.com>")
        #expect(e.body == "Café & more")
        #expect(e.links == ["https://www.example.com/x?a=1&copy=2"])
        #expect(e.attachments == ["lease.pdf"])
        #expect(Stamp.format(e.date) == "2024-01-02T08:04:05Z")
        #expect(Filters.attachments(e, Config(email: "")) != nil)
    }

    @Test func freshCodesAreKept() {
        var e = Email(uid: "1", subject: "Your login code", sender: "a@b.c", body: "", date: Date())
        #expect(Expiry.check(e, now: Date())?.decision == .keep)
        e.date = Date().addingTimeInterval(-7200)
        #expect(Expiry.check(e, now: Date())?.decision == .delete)
    }

    @Test func combinerLearnsAndSparesPeople() throws {
        var rng = SeededRandom(seed: 1)
        let examples = (0..<80).map { i in
            let d = i % 2 == 0
            return TrainingExample(
                features: ["promo": d ? 1 : 0, "noise": Double.random(in: 0...1, using: &rng)], label: d ? .delete : .keep)
        }
        let c = try Combiner.train(examples)
        #expect(c.metrics["false_deletes"] == 0)
        #expect(c.decide(["promo": 1, "noise": 0.5]).0 == .delete)
        #expect(c.decide(["promo": 0, "noise": 0.5]).0 == .keep)
        #expect(c.decide(["promo": 1, "noise": 0.5, "sender.person": 1]).0 == nil)
    }

    private func labelled(_ n: Int) -> [(email: Email, decision: Decision)] {
        (0..<n).map { i in
            let sale = i % 2 == 0
            return (
                Email(uid: "\(i)", subject: sale ? "Sale ends tonight" : "Your rent receipt", sender: sale ? "shop@s.example" : "home@h.example", body: "", date: Date()),
                sale ? .delete : .keep
            )
        }
    }

    @Test func similarEmailsMoveTheModel() throws {
        #expect(Similarity(labelled(10)) == nil)
        let s = try #require(Similarity(labelled(60)))
        let sale = Email(uid: "x", subject: "Sale ends soon", sender: "shop@s.example", body: "", date: Date())
        let rent = Email(uid: "y", subject: "Your rent receipt", sender: "home@h.example", body: "", date: Date())
        #expect(s.deleteShare(sale) > 0.9 && s.deleteShare(rent) < 0.1)
        #expect(s.adjust(0.6, for: sale) > 0.9 && s.adjust(0.6, for: rent) < 0.1)
        #expect(s.adjust(Verdict(delete: true, confidence: 0.6), for: rent).delete == false)
        // Its own label doesn't count: a lone keep among sales still looks like a sale
        var examples = labelled(60)
        examples[0].decision = .keep
        #expect(try #require(Similarity(examples)).deleteShare(examples[0].email) > 0.9)
    }

    @Test func similarityIsOffUnlessTurnedOnAndNeverMovesClaude() throws {
        #expect(Config(email: "").similarity != true)
        var c = Config(email: "")
        let s = Similarity(labelled(60))
        #expect(AIDecider(config: c, cache: nil, claude: nil, local: nil, similarity: s)?.similarity != nil)
        c.plan = .claude
        #expect(AIDecider(config: c, cache: nil, claude: nil, local: nil, similarity: s)?.similarity == nil)
    }
}
