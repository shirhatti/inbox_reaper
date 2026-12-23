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
    s.config.prefetch = false
    return s
}

@MainActor @Suite(.serialized) struct ServiceTests {
    @Test func dryRunChangesNothing() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try s.scanNextPage(5)
        await s.wait()
        #expect(s.current?.status == .ready)
        #expect(s.current?.size == 5)
        #expect(s.current?.remainingAfter == 1)
        #expect(Set(s.items.filter(\.row.isDelete).map(\.id)) == ["11", "13", "14"])
        #expect(server.inbox.count == 6)
        for verb in ["STORE", "COPY", "EXPUNGE", "SELECT"] { #expect(server.seen(verb).isEmpty) }
    }

    @Test func deletesOnlyMarkedEmails() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try s.scanNextPage(6)
        await s.wait()
        s.mark(["11", "13", "12"], .delete)  // 12 isn't a proposed delete: ignored
        s.mark(["16"], .keep)
        s.mark(["16", "14"], .delete, bulk: true)  // a bulk delete respects "Don't delete"
        #expect(Set(s.markedForDelete) == ["11", "13", "14"])
        try s.deleteMarked()
        await s.wait()
        #expect(server.inbox.keys.sorted() == [12, 15, 16])
        #expect(server.trash.sorted() == [11, 13, 14])
        let b = try #require(s.state.batches.first)
        #expect(b.status == .done && b.deleted == 3 && b.remaining == 0 && b.inboxAfter == 3)
        #expect(UnsubscribeSender.list(s.rows(1, "deleted.jsonl")).first?.count == 3)
    }

    @Test func failedCopyToTrashDeletesNothing() async throws {
        let server = try await FakeIMAP(mail)
        server.refuseCopy = true
        let s = try service(server)
        try s.scanNextPage(6)
        await s.wait()
        s.mark(["11"], .delete)
        try s.deleteMarked()
        await s.wait()
        #expect(server.inbox.count == 6)
        #expect(server.seen("STORE").isEmpty)
        #expect(s.job?.failed == true && s.current?.status == .ready && s.markedForDelete == ["11"])
    }

    @Test func refusesPlainExpungeAndRenumberedInbox() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try s.scanNextPage(6)
        await s.wait()
        s.mark(["11"], .delete)
        server.validity = 8
        try s.deleteMarked()
        await s.wait()
        #expect(s.job?.failed == true && server.inbox.count == 6)
        server.validity = 7
        server.uidplus = false
        try s.deleteMarked()
        await s.wait()
        #expect(s.job?.failed == true && server.inbox.count == 6 && server.seen("EXPUNGE").isEmpty)
    }

    @Test func keepsAnEmailThatIsNoLongerTheOneReviewed() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        try s.scanNextPage(6)
        await s.wait()
        server.inbox[11] = message("Your lease")
        s.mark(["11", "13"], .delete)
        try s.deleteMarked()
        await s.wait()
        #expect(server.inbox[11] != nil && server.inbox[13] == nil)
        #expect(s.job?.message.contains("kept 1") == true)
    }

    @Test func survivesADroppedConnectionAndReloads() async throws {
        let server = try await FakeIMAP(mail)
        server.dropNext = true
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let s = try service(server, home: home)
        try s.scanNextPage(6)
        await s.wait()
        #expect(s.items.count == 6)
        s.mark(["14"], .delete)
        let again = try service(server, home: home)
        #expect(again.current?.status == .ready && again.items.count == 6 && again.markedForDelete == ["14"])
        server.inbox[14] = nil
        try again.rescanPage()
        await again.wait()
        #expect(again.items.count == 5 && again.markedForDelete.isEmpty && again.pages.count == 1)
    }

    @Test func pagesAreIndependent() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server)
        for _ in 0..<2 {
            try s.scanNextPage(3)
            await s.wait()
        }
        let (one, two) = (s.pages[0].id, s.pages[1].id)
        #expect(s.pages.map(\.size) == [3, 3] && s.unscanned == 0)
        // Marks survive flipping between pages, and page 2 can be finished first
        s.show(one)
        s.mark(["11"], .delete)
        s.show(two)
        s.mark(["16"], .delete)
        try s.deleteMarked()
        await s.wait()
        #expect(server.inbox.keys.sorted() == [11, 12, 13, 14, 15])
        #expect(s.openID == one && s.markedForDelete == ["11"])
        #expect(s.pages.map(\.status) == [.ready, .done])
        // A stopped or failed rescan leaves the page as it was
        server.validity = 9
        try s.rescanPage()
        await s.wait()
        #expect(s.job?.failed == true && s.items.count == 3 && s.markedForDelete == ["11"])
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
            #expect(s.current?.proposed == expected)
        }
    }

    @Test func onDeviceIsTheDefaultAndStopsIfItCannotLoad() async throws {
        let plan = Config(email: "").plan
        #expect(plan == .local)
        let server = try await FakeIMAP(mail)
        let s = try service(server, plan: plan, local: Fixed(loads: false))
        try s.scanNextPage(6)
        await s.wait()
        #expect(s.job?.failed == true && s.current == nil && server.inbox.count == 6)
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

    @Test func samplesVariedAndRandomEmailsReadOnly() async throws {
        // 60 near-identical sales and four one-offs
        var inbox: [Int: String] = [:]
        for i in 1...60 { inbox[i] = message("Big sale ends tonight \(i)") }
        let odd = ["Flight itinerary flight itinerary", "Dentist reminder dentist reminder", "Rent receipt rent receipt", "Book club book club"]
        for (i, subject) in odd.enumerated() { inbox[61 + i] = message(subject, from: "a\(i)@b\(i).example") }
        let server = try await FakeIMAP(inbox)
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let s = try service(server, home: home)
        try s.sample(12)
        await s.wait()
        #expect(s.samples.count == 12 && Set(s.samples.map(\.uid)).count == 12)
        #expect(s.samples.filter { $0.pickedBy == .random }.count >= 3)
        #expect(s.samples.contains { $0.pickedBy == .cluster })
        #expect(!server.seen("HEADER.FIELDS").isEmpty)
        for verb in ["STORE", "COPY", "EXPUNGE", "SELECT"] { #expect(server.seen(verb).isEmpty) }
        #expect(try service(server, home: home).samples.map(\.pickedBy) == s.samples.map(\.pickedBy))
        // More than there are: takes what's left and stops
        try s.sample(100)
        await s.wait()
        #expect(s.job?.failed == false && s.samples.count == 64)
    }

    @Test func missingClaudeKeyStopsBeforeAnything() async throws {
        let server = try await FakeIMAP(mail)
        let s = try service(server, plan: .claude)
        try s.scanNextPage(6)
        await s.wait()
        #expect(s.job?.failed == true && s.current == nil && s.state.cursor == 0)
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

    @Test func clusterPicksAreDistinctAndSkipEmptyTexts() {
        let texts = (0..<96).map { "sale \(["tonight", "today", "now"][$0 % 3]) shop" } + ["", "rent receipt home", "rent receipt home"]
        var rng = SeededRandom(seed: 3)
        let picked = ClusterPicker.pick(20, from: texts, using: &rng)
        #expect(!picked.isEmpty && picked.count <= 20 && Set(picked).count == picked.count && !picked.contains(96))
        #expect(ClusterPicker.pick(5, from: ["", ""], using: &rng).isEmpty)
    }
}
