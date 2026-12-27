import Foundation
import Observation

public struct Job: Sendable, Equatable {
    public enum Kind: Sendable { case dryRun, sample, train }
    public var kind: Kind
    public var batch: Int?
    public var message: String
    public var running = true
    public var failed = false
    public var progress: RunProgress?
    /// Scans that follow one another until the INBOX is done.
    public var background = false
}

/// Every email has been scanned.
private struct NothingLeft: LocalizedError {
    var errorDescription: String? { "No unreviewed emails left" }
}

/// One account's cleanup. This file scans; `Senders.swift` holds your decisions
/// about what was found, and the only code that moves emails.
///
/// The INBOX is scanned newest first, a page at a time. On disk a page is a
/// "batch", the format shared with the command-line tool.
@MainActor @Observable
public final class ReviewService {
    public let email: String
    public let files: AccountFiles
    public internal(set) var state: ReviewState
    public private(set) var job: Job?
    public var config: Config { didSet { try? files.save(config) } }

    /// Every scanned email still in the INBOX, and your decisions about them.
    var items: [String: ReviewItem] = [:]
    var book = SenderBook()
    public internal(set) var board = SenderBoard()
    /// What the mover is doing now, for the interface.
    public internal(set) var moving: String?
    var movingIDs: Set<Int> = []
    @ObservationIgnored var lastBatch: ContinuousClock.Instant?
    var restoring: Int?
    var ops: [MoveOp] = []
    @ObservationIgnored var mover: Task<Void, Never>?
    @ObservationIgnored var hands: Mailbox?
    /// Emails waiting to be moved to Trash.
    @ObservationIgnored var inFlight: Set<String> = []

    public internal(set) var storage: Storage?
    public internal(set) var loadingStorage = false

    /// The latest unsubscribe result by address, and the ones under way.
    var unsubscribed: [String: UnsubscribeResult] = [:]
    var unsubscribing: Set<String> = []
    @ObservationIgnored var leaving: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var unsubscriber: @Sendable (String) async -> String = { await OneClick.send($0) }
    @ObservationIgnored var takesMail: @Sendable (String) async -> Bool? = { await MailDomain.takesMail($0) }
    /// Senders quiet for this long have stopped by themselves.
    @ObservationIgnored var stoppedAfter: TimeInterval = 365 * 86400
    /// Time to undo a delete before its senders are told: that can't be taken back.
    /// Counted from the move, which itself waits for `cooldown`.
    @ObservationIgnored var grace: Duration = .zero
    /// How long after each decision its delete starts, so undoing a slip costs nothing.
    @ObservationIgnored var cooldown: TimeInterval = 30
    @ObservationIgnored var nap: Task<Void, Never>?

    public private(set) var samples: [Sample] = []
    public private(set) var labels: [String: EmailLabel] = [:]
    public private(set) var combiner: Combiner?

    @ObservationIgnored private let local: LocalClassifier?
    @ObservationIgnored let connect: @Sendable () throws -> Mailbox
    @ObservationIgnored private let claudeKey: @Sendable () throws -> String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cache: VerdictCache?

    public static let minEach = 10

    /// Small, so suggestions keep arriving and stopping loses little.
    @ObservationIgnored var chunk = 500
    /// Clutter you chose to delete that hasn't been queued yet.
    public internal(set) var clearing: [String] = []
    /// What has been queued of it since you chose, and all that was in Trash after the last part.
    @ObservationIgnored var clearingTried: Set<String> = []
    @ObservationIgnored var clearingTrashed = 0
    @ObservationIgnored var clearingFailures = 0
    @ObservationIgnored var clearingPause: Task<Void, Never>?
    /// Which emails deserve a look, by UID.
    @ObservationIgnored var looks: [String: Bool] = [:]
    /// The landing page's numbers, and what they were worked out from.
    @ObservationIgnored var summary: (key: String, value: Dashboard)?
    @ObservationIgnored var boardVersion = 0
    /// A move the server refused for now is tried again after these.
    @ObservationIgnored var moveDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300)]
    /// Waits after a lost connection, the last one repeating.
    @ObservationIgnored var retryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(900)]
    /// Emails a second lately, for time estimates.
    public private(set) var scanRate = 0.0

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
        if let d = try? Data(contentsOf: files.senders) {
            // As with the state: unreadable decisions stop here rather than start over
            book = try JSON.decoder.decode(SenderBook.self, from: d)
        }
        for r in JSON.lines(UnsubscribeResult.self, at: files.unsubscribed) { unsubscribed[r.address] = r }
        for p in pages { load(p.id) }
        refresh()
    }

    /// True while the command-line tool's web app is running: both would write the same files.
    nonisolated public static func commandLineToolIsRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/pgrep")
        // The brackets stop this from matching another pgrep doing the same check
        p.arguments = ["-f", "inbox-reaper [s]erve"]
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    // MARK: state

    public var isBusy: Bool { job?.running == true }

    /// Every page scanned so far, oldest emails first.
    public var pages: [Batch] {
        state.batches.filter { $0.status != .discarded && $0.status != .failed }
            .sorted { ($0.firstUID, $0.id) < ($1.firstUID, $1.id) }
    }
    private var latest: Batch? { pages.filter { $0.size > 0 }.max { $0.id < $1.id } }
    /// Emails the latest page left (nil before the first scan).
    public var unscanned: Int? { latest?.remainingAfter }
    public var isScanningNewPage: Bool { state.batches.contains { $0.status == .dryRun } }
    func save() throws {
        try FileManager.default.createDirectory(at: files.review, withIntermediateDirectories: true)
        try JSON.encoder(pretty: true).encode(state).write(to: files.state, options: .atomic)
    }

    func update(_ id: Int, _ change: (inout Batch) -> Void) throws {
        guard let i = state.batches.firstIndex(where: { $0.id == id }) else { return }
        change(&state.batches[i])
        try save()
    }

    func batch(_ id: Int) -> Batch? { state.batches.first { $0.id == id } }

    public func rows(_ id: Int, _ name: String = "report.jsonl") -> [ReportRow] {
        JSON.lines(ReportRow.self, at: files.batch(id).appending(path: name))
    }

    // MARK: jobs

    private func start(_ new: Job, _ work: @escaping @MainActor () async throws -> String) {
        job = new
        task = Task {
            do { finish(try await work(), failed: false) } catch is CancellationError {
                finish("Stopped", failed: false)
            } catch { finish(error.localizedDescription, failed: true) }
            await local?.unload()
        }
    }

    private func finish(_ message: String, failed: Bool) {
        job?.running = false
        job?.message = message
        job?.failed = failed
    }

    public func stop() {
        if job?.background == true { config.paused = true }
        task?.cancel()
        job?.message = "Stopping…"
    }

    public func dismissJob() { if !isBusy { job = nil } }

    /// Waits for running work (tests).
    public func wait() async {
        await task?.value
        await mover?.value
        for t in leaving.values { await t.value }
    }

    private func check() throws {
        if isBusy { throw ReaperError("Something is still running. Wait for it to finish.") }
        try checkCommandLineTool()
    }

    func checkCommandLineTool() throws {
        if Self.commandLineToolIsRunning() {
            throw ReaperError("The command-line Inbox Reaper is running. Quit it first: both use the same files.")
        }
    }

    // MARK: background scanning

    /// Only free scans run by themselves.
    public var scansByItself: Bool { config.plan != .claude }

    /// Emails still to scan, counting those done in the running scan.
    public var leftToScan: Int? {
        guard let job, job.running, job.kind == .dryRun, let p = job.progress, isScanningNewPage else { return unscanned }
        return unscanned.map { $0 + p.total - p.processed }
    }

    /// Emails scanned, counting those done in the running scan.
    public var scannedNow: Int {
        guard let job, job.running, job.kind == .dryRun, isScanningNewPage else { return scanned }
        return scanned + (job.progress?.processed ?? 0)
    }

    /// Carries on where scanning left off, unless you paused it or never started.
    public func resumeScanning() {
        deleteDecided()
        guard unscanned != nil, config.paused != true, scansByItself, !isBusy else { return }
        scanInBackground()
    }

    /// Scans until the INBOX is done or you pause.
    public func startScanning() throws {
        try check()
        config.paused = false
        scanInBackground()
    }

    private func scanInBackground() {
        job = Job(kind: .dryRun, message: "Scanning", background: true)
        task = Task {
            // The Mac may still sleep; the app just isn't slowed down in the background
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Scanning the INBOX")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            var failures = 0
            var ending = ("Paused", false)
            scanning: while !Task.isCancelled, scansByItself {
                do {
                    try checkCommandLineTool()
                    let id = try newBatch()
                    job?.batch = id
                    _ = try await dryRun(id, chunk) { change in if self.job?.batch == id { change(&self.job!) } }
                    failures = 0
                } catch is CancellationError {
                    break
                } catch is NothingLeft {
                    if let last = latest { try? update(last.id) { $0.remainingAfter = 0 } }
                    ending = ("The whole INBOX has been scanned", false)
                    break
                } catch where Self.isPassing(error) {
                    let delay = retryDelays[min(failures, retryDelays.count - 1)]
                    failures += 1
                    job?.progress = nil
                    let trouble = (error as? IMAPError)?.temporary != nil ? "The mail server is having trouble" : "Can't reach the mail server"
                    job?.message = "\(trouble). Trying again in \(delay.formatted(.units(allowed: [.minutes, .seconds], width: .wide)))."
                    await local?.unload()
                    do { try await Task.sleep(for: delay) } catch { break scanning }
                    job?.message = "Scanning"
                } catch {
                    ending = (error.localizedDescription, true)
                    break
                }
            }
            await local?.unload()
            finish(ending.0, failed: ending.1)
        }
    }

    /// Worth trying again later: the connection or the server failed, not the request.
    static func isPassing(_ error: Error) -> Bool {
        if let e = error as? IMAPError { return e.reconnect || e.temporary != nil }
        return error is URLError
    }

    // MARK: dry run

    public func scanNextPage(_ size: Int) throws {
        try check()
        guard (1...50000).contains(size) else { throw ReaperError("Choose between 1 and 50,000 emails") }
        if isScanningNewPage { throw ReaperError("The next page is already being scanned") }
        config.batchSize = size
        let id = try newBatch()
        start(Job(kind: .dryRun, batch: id, message: "Finding the next emails")) { [self] in
            try await dryRun(id, size) { change in if self.job?.batch == id { change(&self.job!) } }
        }
    }

    private func newBatch() throws -> Int {
        let id = (state.batches.map(\.id).max() ?? 0) + 1
        state.batches.append(Batch(id: id, firstUID: 0, lastUID: 0))
        try save()
        return id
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
            config: config, rules: rules, combiner: combiner, ai: ai, aiLabels: files.aiLabels,
            fast: FastPath.load(files.fastPath))
        return (p, claude)
    }

    private func dryRun(
        _ id: Int, _ size: Int, _ report: @escaping @MainActor ((inout Job) -> Void) -> Void
    ) async throws -> String {
        do {
            let done = state.ranges(except: id)
            let (pipeline, claude) = try pipeline()
            let mailbox = try connect()
            defer { Task { await mailbox.close() } }
            let (validity, all) = try await mailbox.inbox()
            let known = Set(state.batches.compactMap(\.uidvalidity))
            guard known.isEmpty || validity.map(known.contains) == true else {
                throw ReaperError("The mail server renumbered the INBOX since earlier scans, so they can't be continued.")
            }
            // Emails an undo put back have new numbers, but were scanned already
            let left = all.filter { u in items[String(u)] == nil && !done.contains { $0.contains(u) } }
            let uids = Array(left.suffix(size))  // the newest, ascending
            guard !uids.isEmpty else { throw NothingLeft() }
            let dir = files.batch(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(uids.map { "\($0)\n" }.joined().utf8).write(to: dir.appending(path: "uids.txt"))
            guard batch(id)?.status == .dryRun else { throw CancellationError() }
            try update(id) {
                $0.firstUID = uids.first!
                $0.lastUID = uids.last!
                $0.size = uids.count
                $0.uidvalidity = validity
                $0.remainingAfter = left.count - uids.count
            }
            report { $0.message = "Scanning \(uids.count.formatted()) emails" }
            let progress = try await scan(
                uids.reversed().map(String.init), pipeline, claude, mailbox, to: dir.appending(path: "report.jsonl"), report)
            guard batch(id)?.status == .dryRun else { throw CancellationError() }
            try update(id) {
                $0.proposed = progress.deletes
                $0.status = .ready
                $0.cost = progress.cost
            }
            load(id)
            settle()
            deleteDecided()
            await learnFastPath()
            return "Found \(progress.deletes.formatted()) emails to delete out of \(uids.count.formatted())"
        } catch {
            if batch(id)?.status == .dryRun, batch(id)?.size == 0 {
                state.batches.removeAll { $0.id == id }  // never got going: nothing to record
                try? save()
            } else if batch(id)?.status == .dryRun {
                try? update(id) {
                    $0.status = error is CancellationError ? .discarded : .failed
                    $0.error = error is CancellationError ? "stopped" : error.localizedDescription
                    $0.finishedAt = Date()
                }
            }
            throw error
        }
    }

    /// Learns from the AI's answers so far, again whenever there are a third more.
    private func learnFastPath() async {
        guard combiner == nil, let model = config.plan.model else { return }
        let (labels, file) = (files.aiLabels, files.fastPath)
        await Task.detached(priority: .utility) {
            let answers = AILabel.latest(labels, model: model)
            let last = FastPath.load(file)?.scorer.trainedOn ?? 0
            guard answers.count >= FastPath.enough, 3 * min(answers.count, FastPath.most) >= 4 * last else { return }
            if let fast = FastPath.train(answers) {
                try? fast.scorer.save(file)
            } else {
                try? FileManager.default.removeItem(at: file)  // it no longer agrees
            }
        }.value
    }

    private func scan(
        _ uids: [String], _ pipeline: Pipeline, _ claude: ClaudeClient?, _ mailbox: Mailbox, to file: URL,
        _ report: @escaping @MainActor ((inout Job) -> Void) -> Void
    ) async throws -> RunProgress {
        try Data().write(to: file)
        var progress = RunProgress(total: uids.count)
        let started = Date()
        var shown = Date.distantPast
        func publish() async {
            progress.cost = await claude?.spent ?? 0
            progress.rate = Double(progress.processed) / max(0.001, Date().timeIntervalSince(started))
            report { $0.progress = progress }
            if progress.processed > 50 { scanRate = scanRate == 0 ? progress.rate : 0.9 * scanRate + 0.1 * progress.rate }
            shown = Date()
        }
        try await pipeline.run(uids, in: mailbox) { @MainActor row in
            try JSON.append(row, to: file)
            progress.processed += 1
            if row.isDelete { progress.deletes += 1 }
            if Date().timeIntervalSince(shown) > 1 { await publish() }
        }
        await publish()
        return progress
    }

    // MARK: training

    public var labelled: [EmailLabel] { samples.compactMap { labels[$0.uid] } }
    public var canTrain: Bool {
        let keeps = labelled.filter { $0.action == .keep }.count
        return min(keeps, labelled.count - keeps) >= Self.minEach
    }

    /// How fast an email's chance of being picked falls with age.
    static let sampleHalfLife: TimeInterval = 180 * 86400

    /// A random pick without repeats, each email weighted by how new it is:
    /// decisions matter most for the kind of mail still arriving.
    static func recent(_ count: Int, of dates: [String: Date], now: Date = Date(), using rng: inout SeededRandom) -> [String] {
        // Efraimidis-Spirakis, in logs: old weights would underflow
        dates.sorted { $0.key < $1.key }
            .map { uid, date in
                let decay = max(0, now.timeIntervalSince(date)) / sampleHalfLife * log(2)
                return (uid, log(-log(Double.random(in: Double.leastNonzeroMagnitude..<1, using: &rng))) + decay)
            }
            .sorted { $0.1 < $1.1 }.prefix(count).map(\.0)
    }

    /// Saves emails to label, picked by `recent`.
    public func sample(_ count: Int) throws {
        try check()
        guard (1...1000).contains(count) else { throw ReaperError("Sample between 1 and 1,000 emails") }
        start(Job(kind: .sample, message: "Choosing \(count) emails to label")) { [self] in
            let mailbox = try connect()
            defer { Task { await mailbox.close() } }
            let have = Set(samples.map(\.uid))
            var rng = SeededRandom(seed: UInt64(have.count + 1))
            let dates = try await mailbox.overview().dates.filter { !have.contains($0.key) }
            let picked = Self.recent(count, of: dates, using: &rng).sorted { Int($0)! < Int($1)! }
            var progress = RunProgress(total: picked.count)
            for i in stride(from: 0, to: picked.count, by: Mailbox.fetchBatch) {
                let raw = try await mailbox.messages(Array(picked[i..<min(i + Mailbox.fetchBatch, picked.count)]))
                let new = await Task.detached {
                    raw.map {
                        Sample(
                            uid: $0, sampledAt: Date(), email: Email(uid: $0, raw: $1.raw, arrived: $1.arrived),
                            pickedBy: .random)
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
