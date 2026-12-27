import ReaperCore
import SwiftUI

/// Senders to decide on, over everything scanned so far.
struct SendersView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService

    enum Scope: String, CaseIterable, Identifiable {
        case suggested = "Suggested"
        case all = "All Senders"
        var id: String { rawValue }
    }

    /// A delete that waits for a yes, until Undo has proved itself.
    struct Pending {
        var title: String
        var run: () -> Void
    }

    static let oneOffs = "one-offs"
    static let notices = "notices"
    static let stopped = "stopped"

    @State private var scope = Scope.suggested
    @State private var search = ""
    @State private var selection: String?
    /// Emails you ticked or unticked yourself.
    @State private var ticks: [String: Bool] = [:]
    @State private var reading: ReviewItem?
    @State private var pending: Pending?
    @State private var asking = false
    @FocusState private var searching: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        let senders = senders
        let oneOffs = oneOffs
        HStack(spacing: 0) {
            list(senders, oneOffs).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(spacing: 0) { detail(senders, oneOffs) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Insets, so the bars keep their place however long the lists are
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                JobBanner(service: service)
                status
                if !service.board.waiting.isEmpty || service.deletesByItself { waiting }
                Divider()
            }
            .background(.background)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            UndoBar(service: service, shortcut: !searching).background(.background)
        }
        .navigationTitle("Senders")
        .searchable(text: $search, prompt: "Sender or subject")
        .searchFocused($searching)
        .toolbar {
            Picker("Show", selection: $scope) { ForEach(Scope.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
        }
        .sheet(item: $reading) { ReadView(service: service, item: $0) }
        .confirmationDialog(pending?.title ?? "", isPresented: $asking, presenting: pending) { p in
            Button("Move to Trash", role: .destructive) { p.run() }
        } message: { _ in
            Text("Undo hasn't been used on this account yet, so the app asks first. Once Undo has worked, it stops asking.")
        }
        .onAppear {
            selection = selection ?? senders.first?.id
            listFocused = true
        }
    }

    // MARK: data

    private func matches(_ i: ReviewItem) -> Bool {
        search.isEmpty || "\(i.row.sender) \(i.row.subject)".localizedCaseInsensitiveContains(search)
    }

    private var senders: [SenderGroup] {
        service.board.senders.filter { g in
            (scope == .all || !g.stopped && g.suggested.count > 1) && (search.isEmpty || g.items.contains(where: matches))
        }
    }

    private var oneOffs: [ReviewItem] { scope == .all ? [] : service.board.oneOffs.filter(matches) }

    private var notices: [ReviewItem] { scope == .all ? [] : service.board.notices.filter(matches) }
    private var stopped: [ReviewItem] { scope == .all ? [] : service.board.stopped.filter(matches) }
    private func tickedNotices(_ items: [ReviewItem]) -> Set<String> { Set(items.map(\.id).filter { ticks[$0] ?? true }) }

    private func ticked(_ g: SenderGroup) -> Set<String> {
        Set(g.items.map(\.id).filter { ticks[$0] ?? g.suggested.contains($0) })
    }

    /// One-offs start ticked, except those that look like they might matter.
    private func tickedOneOffs(_ items: [ReviewItem]) -> Set<String> {
        Set(items.filter { ticks[$0.id] ?? ($0.tier == .low) }.map(\.id))
    }

    // MARK: deciding

    private func confirm(_ count: Int, _ run: @escaping () -> Void) {
        guard count > 0, !service.undoWorks else { return run() }
        pending = Pending(title: "Move \(count.formatted()) email\(count == 1 ? "" : "s") to Trash?", run: run)
        asking = true
    }

    private func decide(_ g: SenderGroup, _ choice: Choice) {
        let picked = ticked(g)
        if choice == .suggested, picked.isEmpty { return NSSound.beep() }
        let count = choice == .keep ? 0 : choice == .everything ? g.items.count : picked.count
        confirm(count) {
            advance(from: g.id)
            app.attempt { try service.decide(g.address, choice, picked: choice == .suggested ? picked : nil) }
        }
    }

    private func decideOneOffs(_ items: [ReviewItem]) {
        let picked = tickedOneOffs(items)
        confirm(picked.count) {
            app.attempt { try service.decideOneOffs(shown: items, picked: picked) }
        }
    }

    private func decideStopped(_ items: [ReviewItem]) {
        let picked = tickedOneOffs(items)
        confirm(picked.count) {
            app.attempt { try service.decideStopped(shown: items, picked: picked) }
        }
    }

    private func decideNotices(_ items: [ReviewItem]) {
        let picked = tickedNotices(items)
        confirm(picked.count) {
            app.attempt { try service.decideNotices(shown: items, picked: picked) }
        }
    }

    /// Selects the row after this one, which is about to leave the list.
    private func advance(from id: String) {
        let ids = senders.map(\.id) + (oneOffs.isEmpty ? [] : [Self.oneOffs]) + (stopped.isEmpty ? [] : [Self.stopped])
            + (notices.isEmpty ? [] : [Self.notices])
        guard let i = ids.firstIndex(of: id) else { return }
        selection = i + 1 < ids.count ? ids[i + 1] : i > 0 ? ids[i - 1] : nil
    }

    private func press(_ choice: Choice) -> KeyPress.Result {
        guard let g = senders.first(where: { $0.id == selection }) else { return .ignored }
        decide(g, choice)
        return .handled
    }

    // MARK: views

    private var status: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.headline)
                Text(progress).font(.callout).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            Spacer()
            if let job = service.job, job.background, job.running {
                ProgressView().controlSize(.small)
                Button("Pause Scanning") { service.stop() }.disabled(service.config.paused == true)
            } else if !service.isBusy, service.unscanned != 0 {
                if service.scansByItself {
                    Button(service.unscanned == nil ? "Start Scanning" : "Resume Scanning") {
                        app.attempt { try service.startScanning() }
                    }
                    .help("Runs in the background while you decide")
                } else {
                    Button("Scan \(min(service.config.batchSize, service.unscanned ?? .max).formatted())\(service.unscanned == nil ? "" : " More")") {
                        app.attempt { try service.scanNextPage(service.config.batchSize) }
                    }
                    .help("Claude reads the emails nothing else can decide. Expect roughly $5 to $8 for 2,000.")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// What the next few decisions are worth, as nobody wants to decide them all.
    private var headline: String {
        let active = service.board.senders.filter { !$0.stopped && $0.suggested.count > 1 }
        let total = active.reduce(0) { $0 + $1.perMonth }
        guard !active.isEmpty else { return service.board.suggestions == 0 ? "Nothing to decide" : "Only one-off emails left to decide" }
        let top = active.prefix(10).reduce(0) { $0 + $1.perMonth }
        guard active.count > 10, total >= 1 else {
            return "\(active.count.formatted()) sender\(active.count == 1 ? "" : "s") to decide, about \(total.formatted(.number.precision(.fractionLength(0)))) emails a month"
        }
        return "The first 10 senders send \((top / total).formatted(.percent.precision(.fractionLength(0)))) of the mail left to decide"
    }

    private var progress: String {
        let job = service.job.flatMap { $0.background && $0.running ? $0 : nil }
        if job != nil, let f = app.modelDownload { return "Getting the on-device model ready, \(f.formatted(.percent.precision(.fractionLength(0))))" }
        if let job, job.progress == nil, job.message != "Scanning" { return job.message }
        guard let left = service.leftToScan else {
            return job == nil ? "Scanning suggests what to delete. It changes nothing in your INBOX." : "Finding your emails"
        }
        if left == 0 { return "The whole INBOX has been scanned" }
        var s = "\(left.formatted()) emails still to scan"
        if job != nil, service.scanRate > 0 {
            let time = Duration.seconds(Double(left) / service.scanRate)
            s += ", about \(time.formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 1)))"
        }
        return s
    }

    private var waiting: some View {
        let n = service.board.waiting.count
        let auto = service.deletesByItself
        return Notice(
            icon: "arrow.uturn.right.circle",
            text: n == 0 ? "New mail from senders you chose to delete goes to Trash by itself"
                : "\(n.formatted()) more email\(n == 1 ? "" : "s") from senders you already chose to delete"
        ) {
            if n > 0 {
                Button("Move to Trash") { confirm(n) { app.attempt { try service.applyEarlierDecisions() } } }
                    .disabled(service.moving != nil)
            }
            if auto {
                Button("Turn Off") { service.deletesByItself = false }
            } else {
                Button("Always Do This") { confirm(n) { service.deletesByItself = true } }
                    .buttonStyle(.borderedProminent)
                    .disabled(service.moving != nil)
                    .help("Moves these to Trash now, and later ones as they arrive while the app is open")
            }
        }
    }

    private func list(_ senders: [SenderGroup], _ oneOffs: [ReviewItem]) -> some View {
        List(selection: $selection) {
            ForEach(senders) { SenderRow(group: $0).tag($0.id) }
            if !oneOffs.isEmpty { GroupRow(
                count: oneOffs.count, title: "One-off emails", note: "Senders with a single suggestion, to decide together").tag(Self.oneOffs) }
            if !stopped.isEmpty {
                GroupRow(
                    count: stopped.count, title: "Senders that stopped",
                    note: "Nothing for over a year. Clearing these tidies up, but won't reduce new mail"
                ).tag(Self.stopped)
            }
            if !notices.isEmpty {
                GroupRow(
                    count: notices.count, title: "Old notices",
                    note: "Delivery updates, statement notices and calendar reminders over 30 days old"
                ).tag(Self.notices)
            }
        }
        .listStyle(.inset)
        .focused($listFocused)
        .overlay {
            if senders.isEmpty, oneOffs.isEmpty, notices.isEmpty, stopped.isEmpty {
                ContentUnavailableView(
                    search.isEmpty ? "All caught up" : "No matches", systemImage: search.isEmpty ? "checkmark.circle" : "magnifyingglass",
                    description: Text(search.isEmpty ? (service.unscanned == 0 ? "Every sender is decided." : service.isBusy ? "More suggestions appear as emails are scanned." : "Scan more emails to continue.") : "No sender or subject matches."))
            }
        }
        .onKeyPress("d") { press(.suggested) }
        .onKeyPress("e") { press(.everything) }
        .onKeyPress("k") { press(.keep) }
        .onKeyPress(.space) {
            guard let g = senders.first(where: { $0.id == selection }) else { return .ignored }
            reading = g.items.first { g.suggested.contains($0.id) } ?? g.items.first
            return .handled
        }
    }

    @ViewBuilder private func detail(_ senders: [SenderGroup], _ oneOffs: [ReviewItem]) -> some View {
        if selection == Self.oneOffs, !oneOffs.isEmpty {
            let picked = tickedOneOffs(oneOffs)
            VStack(spacing: 0) {
                header("One-off emails", "One suggestion each. Those that might matter start unticked. Unticked emails stay.") {
                    Button(picked.isEmpty ? "Keep All \(oneOffs.count.formatted())" : "Delete \(picked.count.formatted()) Ticked", role: picked.isEmpty ? nil : .destructive) {
                        decideOneOffs(oneOffs)
                    }
                    .buttonStyle(.borderedProminent).tint(picked.isEmpty ? .accentColor : .red)
                }
                Divider()
                EmailList(suggested: oneOffs, ticked: picked, showSender: true, tick: { ticks[$0] = $1 }, read: { reading = $0 })
            }
        } else if selection == Self.stopped, !stopped.isEmpty {
            let items = stopped
            let picked = tickedOneOffs(items)
            VStack(spacing: 0) {
                header("Senders that stopped", "No emails for over a year, so nothing is unsubscribed. Those that might matter start unticked. Unticked emails stay.") {
                    Button(picked.isEmpty ? "Keep All \(items.count.formatted())" : "Delete \(picked.count.formatted()) Ticked", role: picked.isEmpty ? nil : .destructive) {
                        decideStopped(items)
                    }
                    .buttonStyle(.borderedProminent).tint(picked.isEmpty ? .accentColor : .red)
                }
                Divider()
                EmailList(suggested: items, ticked: picked, showSender: true, tick: { ticks[$0] = $1 }, read: { reading = $0 })
            }
        } else if selection == Self.notices, !notices.isEmpty {
            let items = notices
            let picked = tickedNotices(items)
            VStack(spacing: 0) {
                header("Old notices", "The statements and orders themselves stay on each company's website. Unticked emails stay, and nothing is unsubscribed.") {
                    Button(picked.isEmpty ? "Keep All \(items.count.formatted())" : "Delete \(picked.count.formatted()) Ticked", role: picked.isEmpty ? nil : .destructive) {
                        decideNotices(items)
                    }
                    .buttonStyle(.borderedProminent).tint(picked.isEmpty ? .accentColor : .red)
                }
                Divider()
                EmailList(suggested: items, ticked: picked, showSender: true, tick: { ticks[$0] = $1 }, read: { reading = $0 })
            }
        } else if let g = senders.first(where: { $0.id == selection }) {
            let picked = ticked(g)
            VStack(spacing: 0) {
                header(g.name, g.name == g.address ? nil : g.address) {
                    Button("Delete \(picked.count.formatted()) \(picked == g.suggested ? "Suggested" : "Ticked")", role: .destructive) { decide(g, .suggested) }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(picked.isEmpty)
                        .help("Delete the ticked emails, and suggest the same for later ones (D)")
                    Button("Delete All \(g.items.count.formatted())") { decide(g, .everything) }
                        .help("Delete everything from this sender, now and later. Emails with PDF or Word attachments and your Always Keep words stay (E)")
                    Button("Always Keep") { decide(g, .keep) }
                        .help("Keep everything from this sender and stop suggesting it (K)")
                }
                Divider()
                EmailList(
                    suggested: g.items.filter { g.suggested.contains($0.id) }, others: g.items.filter { !g.suggested.contains($0.id) },
                    ticked: picked, showSender: false, tick: { ticks[$0] = $1 }, read: { reading = $0 })
            }
            .id(g.id)
        } else {
            ContentUnavailableView(
                "Choose a sender", systemImage: "person.crop.circle",
                description: Text("D deletes the suggested emails, E deletes everything, K always keeps. Space reads an email."))
        }
    }

    private func header<Buttons: View>(_ title: String, _ subtitle: String?, @ViewBuilder _ buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold)).lineLimit(2)
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
            }
            .textSelection(.enabled)
            HStack { buttons() }.monospacedDigit().fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}

struct SenderRow: View {
    let group: SenderGroup

    var body: some View {
        let shown = group.items.filter { group.suggested.isEmpty || group.suggested.contains($0.id) }
        let kept = group.items.count - group.suggested.count
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(group.perMonth < 1 ? "<1" : group.perMonth.formatted(.number.precision(.fractionLength(0))))
                    .font(.title3.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(group.suggested.isEmpty ? .secondary : .primary)
                Text("a month").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minWidth: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(group.name).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text(group.suggested.isEmpty ? "\(kept.formatted()) emails" : "\(group.suggested.count.formatted()) of \(group.items.count.formatted()) suggested")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(samples(shown)).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// Up to three different subjects.
    private func samples(_ items: [ReviewItem]) -> String {
        var seen: [String] = []
        for i in items where seen.count < 3 && !i.row.subject.isEmpty && !seen.contains(i.row.subject) { seen.append(i.row.subject) }
        return seen.isEmpty ? "(no subject)" : seen.joined(separator: "  ·  ")
    }
}

struct GroupRow: View {
    let count: Int
    let title: String
    let note: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(count.formatted()).font(.title3.weight(.semibold)).monospacedDigit().frame(minWidth: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct EmailList: View {
    let suggested: [ReviewItem]
    var others: [ReviewItem] = []
    let ticked: Set<String>
    let showSender: Bool
    let tick: (String, Bool) -> Void
    let read: (ReviewItem) -> Void
    @State private var selection: String?

    var body: some View {
        List(selection: $selection) {
            if others.isEmpty {
                ForEach(suggested, content: row)
            } else {
                if !suggested.isEmpty { Section("Suggested") { ForEach(suggested, content: row) } }
                Section(suggested.isEmpty ? "Nothing suggested" : "Not suggested") { ForEach(others, content: row) }
            }
        }
        .listStyle(.inset)
        .onKeyPress(.space) {
            guard let i = (suggested + others).first(where: { $0.id == selection }) else { return .ignored }
            read(i)
            return .handled
        }
    }

    private func row(_ i: ReviewItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("Delete", isOn: .init(get: { ticked.contains(i.id) }, set: { tick(i.id, $0) }))
                .toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(i.row.subject.isEmpty ? "(no subject)" : i.row.subject).lineLimit(2)
                if showSender { Text(i.name).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                if i.row.isDelete, i.tier != .low {
                    Label(i.cautions, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            Text(i.row.date, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Button("Read", systemImage: "eye") { read(i) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Read this email (Space)")
        }
        .padding(.vertical, 2)
        .tag(i.id)
    }
}

struct ReadView: View {
    @Environment(\.dismiss) private var dismiss
    let service: ReviewService
    let item: ReviewItem
    @State private var email: Email?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.row.subject.isEmpty ? "(no subject)" : item.row.subject).font(.headline)
                Text(item.row.sender).foregroundStyle(.secondary)
                Text(item.row.date, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary)
                if let a = email?.attachments, !a.isEmpty {
                    Label(a.joined(separator: ", "), systemImage: "paperclip").foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            Divider()
            if let email {
                ScrollView {
                    Text(email.body.isEmpty ? "(no text in this email)" : TextUtils.compactURLs(email.body))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let failure {
                ContentUnavailableView("Can't show this email", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                ProgressView("Getting the email").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 560)
        .focusable().focusEffectDisabled()
        .onKeyPress(.space) {
            dismiss()
            return .handled
        }
        .task {
            do { email = try await service.read(item) } catch { failure = error.localizedDescription }
        }
    }
}

extension SenderAction {
    var summary: String {
        let n = moved.count.formatted()
        let emails = moved.count == 1 ? "email" : "emails"
        if undone { return "Undone" }
        if choice == .keep { return address == nil ? "Kept" : "Always keep" }
        return "Moved \(n) \(emails) to Trash" + (held.isEmpty ? "" : ", kept \(held.count.formatted()) with attachments, your words or changes")
    }
}

/// What just happened, and the way back.
struct UndoBar: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService
    let shortcut: Bool

    var body: some View {
        if service.moving != nil || service.lastAction != nil {
            HStack(spacing: 10) {
                if let m = service.moving {
                    ProgressView().controlSize(.small)
                    Text(m).monospacedDigit()
                } else if let a = service.lastAction {
                    if let e = a.error {
                        Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
                    } else {
                        Text("\(a.name): \(a.summary)" + (service.unsubscribeNote(a).map { ". \($0)" } ?? "")).lineLimit(1)
                    }
                }
                Spacer()
                if let a = service.lastAction {
                    Button("Undo \(a.name)") { app.attempt { try service.undo(a.id) } }
                        .keyboardShortcut(shortcut ? KeyboardShortcut("z") : nil)
                        .lineLimit(1).frame(maxWidth: 320, alignment: .trailing)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.5))
            .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Everything decided so far, newest first.
struct DecidedView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService

    var body: some View {
        List(service.actions.reversed()) { a in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.name).fontWeight(.medium).lineLimit(1)
                    Text(a.summary + (service.unsubscribeNote(a).map { ". \($0)" } ?? "")).font(.callout).foregroundStyle(.secondary)
                    if let e = a.error { Text(e).font(.callout).foregroundStyle(.red) }
                }
                Spacer()
                Text(a.date, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                if service.isRestoring(a.id) {
                    ProgressView().controlSize(.small)
                } else if !a.undone {
                    Button("Undo") { app.attempt { try service.undo(a.id) } }
                }
            }
            .padding(.vertical, 3)
        }
        .overlay {
            if service.actions.isEmpty {
                ContentUnavailableView("Nothing decided yet", systemImage: "clock.arrow.circlepath", description: Text("Senders you delete or keep appear here, and you can undo each one."))
            }
        }
        .navigationTitle("Decided")
    }
}

struct Notice<Action: View>: View {
    var icon: String
    var text: String
    @ViewBuilder var action: Action
    var body: some View {
        HStack {
            Label(text, systemImage: icon)
            Spacer()
            action
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }
}

struct JobBanner: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService

    var body: some View {
        // Background scans report in the status line unless they fail
        if let job = service.job, !job.background || job.failed {
            HStack(spacing: 12) {
                if job.failed {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                } else if !job.running {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                details(job)
                Spacer()
                if job.running {
                    Button("Stop") { service.stop() }
                } else {
                    Button("Dismiss", systemImage: "xmark") { service.dismissJob() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.5))
        }
    }

    private func details(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.message).lineLimit(3)
            if job.running {
                if let f = app.modelDownload {
                    ProgressView(value: f) { Text("Getting the on-device model ready").font(.caption) }
                } else if let p = job.progress, p.total > 0 {
                    ProgressView(value: Double(p.processed), total: Double(p.total))
                    Text(line(p)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        }
    }

    private func line(_ p: RunProgress) -> String {
        var parts = ["\(p.processed.formatted()) of \(p.total.formatted())", "\(p.deletes.formatted()) to delete"]
        if p.rate > 0, p.processed > 20 {
            let left = Duration.seconds(Double(p.total - p.processed) / p.rate)
            parts.append("about \(left.formatted(.units(allowed: [.hours, .minutes, .seconds], maximumUnitCount: 1))) left")
        }
        if p.cost > 0 { parts.append("\(p.cost.formatted(.currency(code: "USD"))) of Claude so far") }
        return parts.joined(separator: " · ")
    }
}
