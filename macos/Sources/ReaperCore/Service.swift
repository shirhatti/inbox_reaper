import Foundation
import Observation

public struct Job: Sendable, Equatable {
    public enum Kind: Sendable { case dryRun, delete, sample, train }
    public var kind: Kind
    public var batch: Int?
    public var message: String
    public var running = true
    public var failed = false
    public var progress: RunProgress?
}

/// One account's cleanup: scan, review, delete, train.
///
/// The INBOX is worked through oldest first in pages. On disk a page is a
/// "batch", the format shared with the command-line tool.
///
/// Emails leave the INBOX only through `delete`, only for UIDs you marked, and
/// only after each one is checked to still be the email you reviewed.
@MainActor @Observable
public final class ReviewService {
    public let email: String
    public let files: AccountFiles
    public private(set) var state: ReviewState
    public private(set) var job: Job?
    public private(set) var prefetchJob: Job?
    public var config: Config { didSet { try? files.save(config) } }

    /// Reviewed batch: its items and your marks.
    public private(set) var openID: Int?
    public private(set) var items: [ReviewItem] = []
    public private(set) var marks: [String: Mark] = [:]

    public private(set) var samples: [Sample] = []
    public private(set) var labels: [String: EmailLabel] = [:]
    public private(set) var combiner: Combiner?

    @ObservationIgnored private let local: LocalClassifier?
    @ObservationIgnored private let connect: @Sendable () throws -> Mailbox
    @ObservationIgnored private let claudeKey: @Sendable () throws -> String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var cache: VerdictCache?

    public static let minEach = 10

    public init(
        email: String, home: URL = AccountFiles.home, local: LocalClassifier? = nil,
        claudeKey: @escaping @Sendable () throws -> String? = { try Accounts.claudeKey() },
        connect: @escaping @Sendable () throws -> Mailbox
    ) throws {
        self.email = email
        self.local = local
        self.claudeKey = claudeKey
        self.connect = connect
        files = AccountFiles(home: home, email: email)
        config = files.loadConfig(email: email)
        if FileManager.default.fileExists(atPath: files.state.path) {
            // A state file that can't be read stops here: starting over would re-offer reviewed mail
            state = try JSON.decoder.decode(ReviewState.self, from: Data(contentsOf: files.state))
            guard state.version == 1, state.email.isEmpty || state.email == email else {
                throw ReaperError("\(files.state.path) belongs to another account or version")
            }
        } else {
            state = ReviewState(email: email)
        }
        for i in state.batches.indices {
            if state.batches[i].status == .dryRun {
                state.batches[i].status = .discarded
                state.batches[i].error = "interrupted"
            } else if state.batches[i].status == .deleting {
                state.batches[i].status = .ready
                state.batches[i].error = "delete was interrupted"
            }
        }
        samples = JSON.lines(Sample.self, at: files.samples)
        for l in JSON.lines(EmailLabel.self, at: files.labels) { labels[l.uid] = l }
        combiner = try? Combiner.load(files.combiner)
        show(current?.id)
    }

    /// True while the command-line tool's web app is running: both would write the same files.
    nonisolated public static func commandLineToolIsRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/pgrep")
        p.arguments = ["-f", "inbox-reaper serve"]
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    // MARK: state

    public var current: Batch? { state.openBatches.first }
    public var openBatch: Batch? { openID.flatMap { id in state.batches.first { $0.id == id } } }
    public var isBusy: Bool { job?.running == true }

    /// Every page scanned so far, oldest emails first.
    public var pages: [Batch] {
        state.batches.filter { $0.status != .discarded && $0.status != .failed }
            .sorted { ($0.firstUID, $0.id) < ($1.firstUID, $1.id) }
    }
    /// Emails after the last scanned page (nil before the first scan).
    public var unscanned: Int? { pages.last { $0.size > 0 }?.remainingAfter }
    public var isScanningNewPage: Bool { state.batches.contains { $0.status == .dryRun } }
    /// The page being scanned again, if any.
    public private(set) var rescanning: Int?
    public func number(_ id: Int?) -> Int { (pages.firstIndex { $0.id == id } ?? pages.count) + 1 }

    private func save() throws {
        try FileManager.default.createDirectory(at: files.review, withIntermediateDirectories: true)
        try JSON.encoder(pretty: true).encode(state).write(to: files.state, options: .atomic)
    }

    private func update(_ id: Int, _ change: (inout Batch) -> Void) throws {
        guard let i = state.batches.firstIndex(where: { $0.id == id }) else { return }
        change(&state.batches[i])
        try save()
    }

    private func batch(_ id: Int) -> Batch? { state.batches.first { $0.id == id } }

    public func rows(_ id: Int, _ name: String = "report.jsonl") -> [ReportRow] {
        JSON.lines(ReportRow.self, at: files.batch(id).appending(path: name))
    }

    private func marksFile(_ id: Int) -> URL { files.batch(id).appending(path: "marks.json") }

    /// Opens a batch's report for review (or for a look back at it).
    public func show(_ id: Int?) {
        openID = id
        items = id.map { ReviewItem.build(rows($0)) } ?? []
        marks = [:]
        if let id, let d = try? Data(contentsOf: marksFile(id)) {
            marks = (try? JSON.decoder.decode([String: Mark].self, from: d)) ?? [:]
        }
    }

    public var canMark: Bool {
        (openBatch?.status == .ready || openBatch?.status == .dryRun) && rescanning != openID
    }

    /// Marks proposed deletes; nil clears. A bulk Delete leaves "Don't delete" marks alone.
    public func mark(_ uids: [String], _ mark: Mark?, bulk: Bool = false) {
        guard canMark, let id = openID else { return }
        let proposed = Set(items.lazy.filter(\.row.isDelete).map(\.id))
        for u in uids where proposed.contains(u) {
            if bulk, mark == .delete, marks[u] == .keep { continue }
            marks[u] = mark
        }
        try? JSON.encoder().encode(marks).write(to: marksFile(id), options: .atomic)
    }

    public var markedForDelete: [String] { marks.filter { $0.value == .delete }.map(\.key) }

    // MARK: jobs

    private func start(_ new: Job, _ work: @escaping @MainActor () async throws -> String) {
        job = new
        task = Task {
            do { finish(try await work(), failed: false) } catch is CancellationError {
                finish("Stopped", failed: false)
            } catch { finish(error.localizedDescription, failed: true) }
            await local?.unload()
            if new.kind == .dryRun || new.kind == .delete, job?.failed == false, job?.message != "Stopped" {
                prefetchNext()
            }
        }
    }

    private func finish(_ message: String, failed: Bool) {
        job?.running = false
        job?.message = message
        job?.failed = failed
    }

    public func stop() {
        guard job?.kind != .delete else { return }  // a delete always runs to its check
        task?.cancel()
        job?.message = "Stopping…"
    }

    public func stopPrefetch() { prefetchTask?.cancel() }
    public func dismissJob() { if !isBusy { job = nil } }

    /// Waits for running work (tests).
    public func wait() async {
        await task?.value
        await prefetchTask?.value
    }

    private func check() throws {
        if isBusy { throw ReaperError("Something is still running. Wait for it to finish.") }
        if Self.commandLineToolIsRunning() {
            throw ReaperError("The command-line Inbox Reaper is running. Quit it first: both use the same files.")
        }
    }

    // MARK: dry run

    public func scanNextPage(_ size: Int) throws {
        try check()
        guard (1...50000).contains(size) else { throw ReaperError("Choose between 1 and 50,000 emails") }
        if isScanningNewPage { throw ReaperError("The next page is already being scanned") }
        config.batchSize = size
        let id = try newBatch(prefetched: false)
        show(id)
        start(Job(kind: .dryRun, batch: id, message: "Finding the next emails")) { [self] in
            try await dryRun(id, size) { change in if self.job?.batch == id { change(&self.job!) } }
        }
    }

    private func newBatch(prefetched: Bool) throws -> Int {
        let id = (state.batches.map(\.id).max() ?? 0) + 1
        let cursor = state.cursor
        state.batches.append(Batch(id: id, firstUID: cursor + 1, lastUID: cursor, prefetched: prefetched))
        try save()
        return id
    }

    /// Prepares the batch after the one under review, when that's turned on.
    private func prefetchNext() {
        let open = state.openBatches
        guard config.prefetch, open.count == 1, open[0].status == .ready, (open[0].remainingAfter ?? 0) > 0,
            prefetchJob?.running != true, let id = try? newBatch(prefetched: true)
        else { return }
        let size = config.batchSize
        prefetchJob = Job(kind: .dryRun, batch: id, message: "Scanning the next page")
        prefetchTask = Task {
            do {
                let message = try await dryRun(id, size) { change in
                    if self.prefetchJob?.batch == id { change(&self.prefetchJob!) }
                }
                prefetchJob?.message = message
            } catch {
                prefetchJob?.failed = !(error is CancellationError)
                prefetchJob?.message = error is CancellationError ? "Stopped" : error.localizedDescription
            }
            prefetchJob?.running = false
            await local?.unload()
        }
    }

    private func pipeline() throws -> (Pipeline, ClaudeClient?) {
        let rules = try RuleSet.load(files.rules)
        let combiner = try Combiner.load(files.combiner)
        var claude: ClaudeClient?
        if config.plan == .claude {
            guard let key = try claudeKey(), !key.isEmpty else {
                throw ReaperError("Add your Claude API key in Settings, or choose another AI there.")
            }
            claude = ClaudeClient(key: key)
        }
        if cache == nil { cache = VerdictCache(files.aiCache) }
        let ai = AIDecider(
            config: config, cache: cache, claude: claude, local: local,
            similarity: config.similarity == true ? Similarity(samples, labels) : nil)
        let p = try Pipeline(
            config: config, rules: rules, combiner: combiner, ai: ai, aiLabels: files.aiLabels)
        return (p, claude)
    }

    private func dryRun(
        _ id: Int, _ size: Int, _ report: @escaping @MainActor ((inout Job) -> Void) -> Void
    ) async throws -> String {
        do {
            let after = state.batches.filter { $0.id != id && $0.status != .discarded && $0.status != .failed }
                .map(\.lastUID).max() ?? 0
            let (pipeline, claude) = try pipeline()
            let mailbox = try connect()
            defer { Task { await mailbox.close() } }
            let (validity, all) = try await mailbox.inbox()
            let known = Set(state.batches.compactMap(\.uidvalidity))
            guard known.isEmpty || validity.map(known.contains) == true else {
                throw ReaperError("The mail server renumbered the INBOX since earlier scans, so they can't be continued.")
            }
            let later = all.filter { $0 > after }
            let uids = Array(later.prefix(size))
            guard !uids.isEmpty else { throw ReaperError("No unreviewed emails left") }
            let dir = files.batch(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(uids.map { "\($0)\n" }.joined().utf8).write(to: dir.appending(path: "uids.txt"))
            guard batch(id)?.status == .dryRun else { throw CancellationError() }
            try update(id) {
                $0.firstUID = uids.first!
                $0.lastUID = uids.last!
                $0.size = uids.count
                $0.uidvalidity = validity
                $0.remainingAfter = later.count - uids.count
            }
            report { $0.message = "Scanning \(uids.count.formatted()) emails" }
            let progress = try await scan(
                uids.map(String.init), pipeline, claude, mailbox, to: dir.appending(path: "report.jsonl"),
                showing: id, report)
            guard batch(id)?.status == .dryRun else { throw CancellationError() }
            try update(id) {
                $0.proposed = progress.deletes
                $0.status = .ready
                $0.cost = progress.cost
            }
            return "Found \(progress.deletes.formatted()) emails to delete out of \(uids.count.formatted())"
        } catch {
            if batch(id)?.status == .dryRun {
                try? update(id) {
                    $0.status = error is CancellationError ? .discarded : .failed
                    $0.error = error is CancellationError ? "stopped" : error.localizedDescription
                    $0.finishedAt = Date()
                }
            }
            throw error
        }
    }

    private func scan(
        _ uids: [String], _ pipeline: Pipeline, _ claude: ClaudeClient?, _ mailbox: Mailbox, to file: URL,
        showing id: Int?, _ report: @escaping @MainActor ((inout Job) -> Void) -> Void
    ) async throws -> RunProgress {
        try Data().write(to: file)
        var progress = RunProgress(total: uids.count)
        var rows: [ReportRow] = []
        let started = Date()
        var shown = Date.distantPast
        func publish() async {
            progress.cost = await claude?.spent ?? 0
            progress.rate = Double(progress.processed) / max(0.001, Date().timeIntervalSince(started))
            report { $0.progress = progress }
            if let id, openID == id { items = ReviewItem.build(rows) }
            shown = Date()
        }
        try await pipeline.run(uids, in: mailbox) { @MainActor row in
            try JSON.append(row, to: file)
            rows.append(row)
            progress.processed += 1
            if row.isDelete { progress.deletes += 1 }
            if Date().timeIntervalSince(shown) > 1 { await publish() }
        }
        await publish()
        return progress
    }

    /// Decides the open page's emails afresh. The old answers stay until the
    /// new ones are complete; your marks on the page are then cleared.
    public func rescanPage() throws {
        try check()
        guard let b = openBatch, b.status == .ready else { throw ReaperError("This page isn't ready to scan again") }
        rescanning = b.id
        start(Job(kind: .dryRun, batch: b.id, message: "Scanning this page again")) { [self] in
            defer { rescanning = nil }
            let (pipeline, claude) = try pipeline()
            let mailbox = try connect()
            defer { Task { await mailbox.close() } }
            let (validity, all) = try await mailbox.inbox()
            guard b.uidvalidity == nil || validity == b.uidvalidity else {
                throw ReaperError("The mail server renumbered the INBOX since this page was scanned.")
            }
            let uids = all.filter { (b.firstUID...b.lastUID).contains($0) }.map(String.init)
            let new = files.batch(b.id).appending(path: "report.new.jsonl")
            defer { try? FileManager.default.removeItem(at: new) }
            let progress = try await scan(uids, pipeline, claude, mailbox, to: new, showing: nil) { change in
                if self.job?.batch == b.id { change(&self.job!) }
            }
            try Data(contentsOf: new).write(
                to: files.batch(b.id).appending(path: "report.jsonl"), options: .atomic)
            try? FileManager.default.removeItem(at: marksFile(b.id))
            try update(b.id) {
                $0.proposed = progress.deletes
                $0.size = uids.count
                $0.cost = ($0.cost ?? 0) + progress.cost
                $0.error = nil
            }
            if openID == b.id { show(b.id) }
            return "Found \(progress.deletes.formatted()) emails to delete out of \(uids.count.formatted())"
        }
    }

    // MARK: delete

    /// Moves the open page's marked emails to Trash and finishes the page.
    public func deleteMarked() throws {
        try check()
        guard let b = openBatch, b.status == .ready else {
            throw ReaperError("This page is still being scanned")
        }
        let report = Dictionary(rows(b.id).filter(\.isDelete).map { ($0.uid, $0) }) { _, new in new }
        let marked = markedForDelete.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
        guard marked.allSatisfy({ report[$0] != nil }) else {
            throw ReaperError("Some marked emails aren't on this page; nothing was deleted")
        }
        try Data(marked.map { "\($0)\n" }.joined().utf8)
            .write(to: files.batch(b.id).appending(path: "delete.txt"))
        guard !marked.isEmpty else {
            try update(b.id) {
                $0.marked = 0
                $0.status = .done
                $0.finishedAt = Date()
            }
            showNext(after: b)
            job = Job(kind: .delete, batch: b.id, message: "Kept everything on that page", running: false)
            prefetchNext()
            return
        }
        try update(b.id) {
            $0.marked = marked.count
            $0.status = .deleting
        }
        start(Job(kind: .delete, batch: b.id, message: "Moving \(marked.count) emails to Trash")) { [self] in
            do { return try await delete(b, marked, report) } catch {
                try? update(b.id) {
                    $0.status = .ready
                    $0.error = error.localizedDescription
                }
                throw error
            }
        }
    }

    /// The next page to review, or the end of the list.
    private func showNext(after b: Batch) {
        show((pages.first { $0.isOpen && $0.firstUID > b.firstUID } ?? current)?.id)
    }

    private func delete(_ b: Batch, _ marked: [String], _ report: [String: ReportRow]) async throws -> String {
        let mailbox = try connect()
        defer { Task { await mailbox.close() } }
        let (validity, before) = try await mailbox.inbox()
        guard b.uidvalidity == nil || validity == b.uidvalidity else {
            throw ReaperError("The mail server renumbered the INBOX since the dry run: nothing was deleted")
        }
        let present = Set(before.map(String.init))
        let todo = marked.filter(present.contains)
        let log = files.batch(b.id).appending(path: "deleted.jsonl")
        var held = 0
        var progress = RunProgress(total: todo.count)
        for i in stride(from: 0, to: todo.count, by: Mailbox.deleteBatch) {
            let chunk = Array(todo[i..<min(i + Mailbox.deleteBatch, todo.count)])
            var raw: [String: Data] = [:]
            for j in stride(from: 0, to: chunk.count, by: Mailbox.fetchBatch) {
                raw.merge(try await mailbox.fetch(Array(chunk[j..<min(j + Mailbox.fetchBatch, chunk.count)]))) { a, _ in a }
            }
            let config = config
            let sure = await Task.detached { [raw] in
                chunk.filter { uid in
                    guard let data = raw[uid], let seen = report[uid] else { return false }
                    return Self.isSafe(Email(uid: uid, raw: data), toDelete: seen, config)
                }
            }.value
            held += chunk.count - sure.count
            try await mailbox.moveToTrash(sure)
            for uid in sure { try JSON.append(report[uid]!, to: log) }
            progress.processed += chunk.count
            progress.deletes += sure.count
            job?.progress = progress
        }
        let after = Set(try await mailbox.inbox().uids.map(String.init))
        let deleted = Set(rows(b.id, "deleted.jsonl").filter(\.isDelete).map(\.uid)).subtracting(after)
        let remaining = marked.filter(after.contains).count
        try update(b.id) {
            $0.deleted = deleted.count
            $0.remaining = remaining
            $0.inboxAfter = after.count
            $0.status = .done
            $0.finishedAt = Date()
            $0.error = nil
        }
        if openID == b.id { showNext(after: b) }
        return "Moved \(deleted.count) of \(marked.count) emails to Trash"
            + (held > 0 ? "; kept \(held) that no longer matched what you reviewed" : "")
            + (remaining > held ? "; \(remaining - held) are unexpectedly still in the INBOX" : "")
            + ". The INBOX now has \(after.count) emails."
    }

    /// Last look before a delete: still the reviewed email, and no hard keep applies.
    nonisolated static func isSafe(_ e: Email, toDelete seen: ReportRow, _ c: Config) -> Bool {
        e.sender == seen.sender && e.subject == seen.subject
            && Filters.attachments(e, c) == nil && Filters.keywords(e, c) == nil
            && Filters.whitelist(e, c) == nil
    }

    // MARK: training

    public var labelled: [EmailLabel] { samples.compactMap { labels[$0.uid] } }
    public var canTrain: Bool {
        let keeps = labelled.filter { $0.action == .keep }.count
        return min(keeps, labelled.count - keeps) >= Self.minEach
    }

    /// Adds emails to label: a quarter at random, to measure accuracy on, and
    /// the rest picked to differ from each other.
    public func sample(_ count: Int) throws {
        try check()
        guard (1...1000).contains(count) else { throw ReaperError("Sample between 1 and 1,000 emails") }
        start(Job(kind: .sample, message: "Choosing \(count) emails to label")) { [self] in
            let mailbox = try connect()
            defer { Task { await mailbox.close() } }
            let have = Set(samples.map(\.uid))
            var rng = SeededRandom(seed: UInt64(have.count + 1))
            let pool = try await mailbox.inbox().uids.map(String.init).filter { !have.contains($0) }
            let shuffled = pool.shuffled(using: &rng)
            let random = Array(shuffled.prefix((count + 3) / 4))
            // Sender and subject of enough others to choose from
            let others = Array(shuffled.dropFirst(random.count).prefix(max(1000, 4 * count)))
            var heads: [(uid: String, text: String)] = []
            for i in stride(from: 0, to: others.count, by: 250) {
                let raw = try await mailbox.fetch(Array(others[i..<min(i + 250, others.count)]), headersOnly: true)
                heads += raw.map { uid, d in
                    let e = Email(uid: uid, raw: d)
                    return (uid, "\(e.sender): \(e.subject)")
                }
            }
            heads.sort { Int($0.uid)! < Int($1.uid)! }
            let wanted = count - random.count
            var varied = await Task.detached { [heads, rng] in
                var rng = rng
                return ClusterPicker.pick(wanted, from: heads.map(\.text), using: &rng).map { heads[$0].uid }
            }.value
            let clusters = Set(varied)
            // Groups can share an email: make up the number at random
            varied += others.filter { !clusters.contains($0) }.prefix(wanted - varied.count)
            let picked = (random + varied).sorted { Int($0)! < Int($1)! }
            var progress = RunProgress(total: picked.count)
            for i in stride(from: 0, to: picked.count, by: Mailbox.fetchBatch) {
                let raw = try await mailbox.fetch(Array(picked[i..<min(i + Mailbox.fetchBatch, picked.count)]))
                let new = await Task.detached {
                    raw.map {
                        Sample(
                            uid: $0, sampledAt: Date(), email: Email(uid: $0, raw: $1),
                            pickedBy: clusters.contains($0) ? .cluster : .random)
                    }
                        .sorted { Int($0.uid)! < Int($1.uid)! }
                }.value
                for s in new { try JSON.append(s, to: files.samples) }
                samples += new
                progress.processed += new.count
                job?.progress = progress
            }
            return "Added \(progress.processed) emails to label"
        }
    }

    public func label(_ l: EmailLabel) throws {
        guard samples.contains(where: { $0.uid == l.uid }) else { throw ReaperError("That email isn't in the sample") }
        try JSON.append(l, to: files.labels)
        labels[l.uid] = l
    }

    public func train() throws {
        try check()
        guard canTrain else { throw ReaperError("Label at least \(Self.minEach) keeps and \(Self.minEach) deletes first") }
        start(Job(kind: .train, message: "Training the combiner")) { [self] in
            let (samples, labels, config, files) = (samples, labels, config, files)
            let trained = try await Task.detached {
                let hand = Training.examples(samples, labels, config, try RuleSet.load(files.rules))
                let ai = AILabel.examples(files.aiLabels, excluding: Set(labels.keys))
                return try Combiner.train(hand + ai, maxFalseDelete: ai.isEmpty ? 0 : 0.01)
            }.value
            if FileManager.default.fileExists(atPath: files.combiner.path) {
                let old = files.root.appending(path: "combiner.previous.json")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.copyItem(at: files.combiner, to: old)
            }
            try trained.save(files.combiner)
            combiner = trained
            let m = trained.metrics
            return "Trained on \(trained.trainedOn) emails: \(Int(m["hand_false_deletes"] ?? 0)) wrong deletes of your labels in cross-validation. Used from the next scan."
        }
    }
}
