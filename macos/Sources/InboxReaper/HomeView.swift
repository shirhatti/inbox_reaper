import Charts
import ReaperCore
import SwiftUI

/// Where things stand, and the few tasks that change it.
struct HomeView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService

    @State private var rate: IncomingRate?
    @State private var failed = 0
    @State private var span = Span.quarter
    @State private var pointed: Date?
    /// The task Return does.
    @State private var chosen = 0
    @FocusState private var focused: Bool
    @State private var pending: Pending?
    @Environment(\.colorScheme) private var scheme

    enum Span: String, CaseIterable, Identifiable {
        case quarter = "3 Months"
        case year = "1 Year"
        case all = "All"
        var id: String { rawValue }
        var days: Int { self == .quarter ? 91 : self == .year ? 365 : .max }
    }

    private static let arrived = "Arrived"
    private static let stayed = "Reach your inbox"
    private static let decided = "After “Stop mail you already decided on”"
    private static let stop = "Stop mail you already decided on"
    private var blue: Color { scheme == .dark ? Color(red: 0.2, green: 0.549, blue: 0.929) : Color(red: 0.145, green: 0.49, blue: 0.878) }
    private var orange: Color { scheme == .dark ? Color(red: 0.906, green: 0.4, blue: 0.141) : Color(red: 0.957, green: 0.447, blue: 0.188) }
    private func number(_ n: Double) -> String { n.formatted(.number.precision(.fractionLength(n < 10 ? 1 : 0))) }
    private func bytes(_ n: Int) -> String { n.formatted(.byteCount(style: .file)) }

    var body: some View {
        let d = service.dashboard
        VStack(alignment: .leading, spacing: 0) {
            JobBanner(service: service)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    graph(d)
                    if service.trashed > 0 { trashed(service.trashed) }
                    tasks(d)
                    if let s = service.storage { storage(s) }
                }
                .padding(20)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                KeyHints("↑↓ Choose", "Return Do it", "⌘Z Undo", "⌘1–4 Pages")
                UndoBar(service: service, shortcut: true)
            }
            .background(.background)
        }
        .confirming($pending)
        .navigationTitle("Home")
        .task(id: service.incomingVersion) {
            // Deletes come in bursts: draw once they settle
            if rate != nil { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return }
            rate = await service.incomingRate()
        }
        .task(id: service.unsubscribeVersion) {
            failed = service.unsubscribeSenders().count { if case .failed = $0.state { true } else { false } }
        }
        // On its own: leaving this page must not stop it
        .onAppear { Task { await service.loadStorage() } }
    }

    private func confirm(_ count: Int, _ run: @escaping () -> Void) {
        guard count > 0, !service.undoWorks else { return run() }
        pending = Pending(count, run)
    }

    private func trashed(_ n: Int) -> some View {
        HStack(spacing: 6) {
            Label("\(n.formatted()) email\(n == 1 ? "" : "s") moved to Trash so far. Next milestone: \(Quest.milestone(after: n).formatted())", systemImage: "medal").monospacedDigit()
            Button("Show") { app.show(.decided) }.buttonStyle(.link)
        }
    }

    // MARK: graph

    @ViewBuilder private func graph(_ d: Dashboard) -> some View {
        if service.unscanned != 0 { ScanStatus(service: service) }
        if let rate, !rate.days.isEmpty {
            headline(rate)
            chart(rate, Array(rate.days.suffix(span.days)), preview: service.unscanned == 0 && d.waitingPerDay >= 0.1)
                .frame(height: 270)
        } else if service.loadingStorage, service.storage == nil {
            ProgressView("Counting your emails").frame(maxWidth: .infinity).frame(height: 300)
        } else if rate == nil, service.unscanned != 0 {
            ContentUnavailableView {
                Label("No graph yet", systemImage: "chart.xyaxis.line")
            } description: {
                Text("Couldn't get your emails' dates from the mail server.")
            } actions: {
                Button("Try Again") { Task { await service.loadStorage() } }
            }
            .frame(maxWidth: .infinity).frame(height: 300)
        } else if rate != nil {
            ContentUnavailableView("Not enough emails yet", systemImage: "chart.xyaxis.line").frame(maxWidth: .infinity).frame(height: 300)
        } else {
            ProgressView().frame(maxWidth: .infinity).frame(height: 340)
        }
    }

    private func headline(_ rate: IncomingRate) -> some View {
        let month = rate.days.suffix(30)
        let n = Double(max(1, month.count))
        let stayed = Double(month.reduce(0) { $0 + $1.stayed }) / n
        let arrived = Double(month.reduce(0) { $0 + $1.arrived }) / n
        return HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(number(stayed)).font(.system(size: 40, weight: .semibold))
                    Text("emails a day reach your inbox").font(.title3)
                }
                Text(note(rate, arrived)).font(.callout).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Picker("Period", selection: $span) { ForEach(Span.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    private func note(_ rate: IncomingRate, _ arrived: Double) -> String {
        if let since = rate.since, let before = rate.before {
            return "\(number(since)) a day arrive since unsubscribing began, \(number(before)) before"
        }
        return "Last \(min(30, rate.days.count).formatted()) days. \(number(arrived)) a day arrive before your deletes."
    }

    private func chart(_ rate: IncomingRate, _ days: [IncomingRate.Day], preview: Bool) -> some View {
        let first = days[0].date
        let last = days[days.count - 1].date
        let shown = pointed.flatMap { p in days.min { abs($0.date.timeIntervalSince(p)) < abs($1.date.timeIntervalSince(p)) } }
        let solid = StrokeStyle(lineWidth: 2)
        let dashed = StrokeStyle(lineWidth: 2, dash: [3, 3])
        var names = [Self.arrived, Self.stayed]
        var colors = [blue, orange]
        if preview {
            names.append(Self.decided)
            colors.append(orange.opacity(0.75))
        }
        return Chart {
            line(days, Self.arrived, \.arrivedAverage, solid)
            line(days, Self.stayed, \.stayedAverage, solid)
            if preview { line(days, Self.decided, \.decidedAverage, dashed) }
            if let began = rate.began, began >= first {
                RuleMark(x: .value("Day", began)).lineStyle(.init(lineWidth: 1)).foregroundStyle(Color.secondary)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text("Unsubscribing began").font(.caption).foregroundStyle(.secondary)
                    }
                // Only once there's an after to compare with
                if let before = rate.before, let since = rate.since {
                    trend("Before", before, Calendar.current.date(byAdding: .day, value: -30, to: began)!, began)
                    trend("Since", since, began, last)
                }
            }
            if let shown {
                RuleMark(x: .value("Day", shown.date)).lineStyle(.init(lineWidth: 1)).foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { tooltip(shown, preview) }
            }
        }
        .chartForegroundStyleScale(domain: names, range: colors)
        .chartLegend(position: .top, alignment: .leading)
        .chartXScale(domain: first...max(last, rate.began.map { $0 >= first ? $0 : last } ?? last))
        .chartXSelection(value: $pointed)
        .chartYAxis {
            AxisMarks { _ in
                AxisGridLine(stroke: .init(lineWidth: 0.5))
                AxisValueLabel()
            }
        }
        .accessibilityLabel("Emails a day, average of the last 7 days")
    }

    private func line(_ days: [IncomingRate.Day], _ name: String, _ value: KeyPath<IncomingRate.Day, Double>, _ style: StrokeStyle) -> some ChartContent {
        ForEach(days) { d in
            LineMark(x: .value("Day", d.date), y: .value("Emails a day", d[keyPath: value]), series: .value("Line", name))
                .foregroundStyle(by: .value("Line", name))
                .lineStyle(style)
        }
    }

    /// The mean of what arrived over a stretch.
    private func trend(_ name: String, _ value: Double, _ from: Date, _ to: Date) -> some ChartContent {
        ForEach([from, to], id: \.self) { x in
            LineMark(x: .value("Day", x), y: .value("Emails a day", value), series: .value("Line", name))
                .lineStyle(.init(lineWidth: 1.5, dash: [6, 4]))
                .foregroundStyle(Color.secondary)
        }
    }

    private func tooltip(_ d: IncomingRate.Day, _ preview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("7 days to \(d.date.formatted(.dateTime.month().day().year()))").font(.caption).foregroundStyle(.secondary)
            key(blue, d.arrivedAverage, Self.arrived)
            key(orange, d.stayedAverage, Self.stayed)
            if preview { key(orange.opacity(0.75), d.decidedAverage, Self.decided) }
        }
        .font(.callout)
        .padding(8)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(.quaternary) }
    }

    private func key(_ color: Color, _ value: Double, _ name: String) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 12, height: 2)
            Text(value.formatted(.number.precision(.fractionLength(1)))).fontWeight(.semibold).monospacedDigit()
            Text(name).foregroundStyle(.secondary)
        }
    }

    // MARK: quests

    struct Job {
        var button: String
        var note: String
        var moves = false
        var run: () -> Void
    }

    /// A goal, how far along it is, and the one thing to do next for it.
    struct Goal: Identifiable {
        var title: String
        var icon: String
        /// Nil until it can be worked out.
        var quest: Quest?
        var score: String
        var next: Job?
        var id: String { title }
    }

    /// In order of what cuts your mail most: newer senders before old junk.
    private func goals(_ d: Dashboard) -> [Goal] {
        let quiet = rate.map(d.quiet)
        let junk = d.junk(trashed: service.trashed)
        return [
            Goal(
                title: "Quiet the inbox", icon: "bell.slash", quest: quiet,
                score: quiet.map { "\(number($0.done)) emails a day stopped" + ($0.isComplete ? ". No other sender is worth deciding for now" : ", up to \(number($0.left)) more to stop") } ?? "Counting what arrives",
                next: quietStep(d)),
            Goal(
                title: "Clear the old junk", icon: "trash", quest: junk,
                score: "\(service.trashed.formatted()) cleared" + (junk.isComplete ? "" : ", \((d.clutter.count + d.waiting).formatted()) to go"),
                next: junkStep(d)),
            Goal(
                title: "Sharpen search", icon: "magnifyingglass", quest: d.search,
                score: "\(share(d.search)) of the emails search looks through are worth keeping", next: searchStep(d)),
            Goal(
                title: "Free up space", icon: "internaldrive", quest: d.space,
                score: d.space.map { "\(share($0)) of \(bytes(Int($0.done + $0.left))) in your inbox is worth keeping" } ?? "Asking the mail server for sizes",
                next: spaceStep()),
        ]
    }

    /// Never says 100% with some left.
    private func share(_ q: Quest) -> String {
        (q.isComplete ? 1 : min(0.99, q.progress)).formatted(.percent.precision(.fractionLength(0)))
    }

    private func quietStep(_ d: Dashboard) -> Job? {
        // Already on their way by themselves: get on with the rest meanwhile
        if d.waiting > 0, !(service.deletesByItself && d.loudestMatter) {
            return Job(
                button: "Move \(d.waiting.formatted()) and Keep Doing It",
                note: "Moves the \(d.waiting.formatted()) waiting from senders you decided to Trash, then new ones as they arrive while the app is open.", moves: true
            ) { confirm(d.waiting) { service.deletesByItself = true } }
        }
        guard d.loudestMatter else { return nil }
        return Job(
            button: "Decide \(d.loudest.count.formatted())",
            note: (d.loudest.count == 1 ? "Your loudest sender sends" : "Your \(d.loudest.count) loudest senders send")
                + " \(number(d.loudestPerDay)) a day. One key each: delete or always keep."
        ) { app.show(.senders, .init(senders: d.loudest)) }
    }

    private func junkStep(_ d: Dashboard) -> Job? {
        if !service.clearing.isEmpty {
            return Job(
                button: "Stop",
                note: "Moving to Trash in parts of 500. Keep the app open. Stop leaves the rest in your inbox; each part can be undone on the Decided page."
            ) { service.stopClearing() }
        }
        guard !d.clutter.isEmpty else { return nil }
        return Job(
            button: "Move \(d.clutter.count.formatted()) to Trash",
            note: "Old delivery updates and calendar reminders, and safe suggestions from senders silent for a year. Leaves out receipts, statements and mail from people.",
            moves: true
        ) { confirm(d.clutter.count) { app.attempt { try service.clearClutter() } } }
    }

    private func searchStep(_ d: Dashboard) -> Job? {
        guard d.oldBulk > 0 else { return nil }
        return Job(
            button: "Decide \(d.oldBulk.formatted())",
            note: "\(d.oldBulk.formatted()) sender\(d.oldBulk == 1 ? "" : "s") that stopped over a year ago left \(d.oldEmails.formatted()) notifications and ads. One key each, biggest first."
        ) { app.show(.senders, .init(old: true)) }
    }

    private func spaceStep() -> Job? {
        let biggest = service.board.biggest
        guard let s = service.storage, !biggest.isEmpty else { return nil }
        let archived = biggest.count(where: \.isArchived)
        return Job(
            button: "Pick From Biggest",
            note: "Your \(biggest.count.formatted()) biggest emails\(archived > 0 ? ", \(archived.formatted()) of them archived," : "") take \(bytes(service.size(biggest))). "
                + (s.archiveNote.map { $0 + " " } ?? "") + "Space comes back once Trash is emptied."
        ) { app.show(.senders, .init(pile: SendersView.biggest)) }
    }

    @ViewBuilder private func tasks(_ d: Dashboard) -> some View {
        let goals = goals(d)
        let current = min(chosen, goals.count - 1)
        let complete = goals.count { $0.quest?.isComplete == true }
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Quests").font(.title3.weight(.semibold))
                Text(complete == goals.count ? "All complete" : "\(complete) of \(goals.count) complete").foregroundStyle(.secondary)
            }
            ForEach(Array(goals.enumerated()), id: \.element.id) { i, goal in
                QuestCard(goal: goal, chosen: i == current, busy: service.moving != nil).onTapGesture { chosen = i }
            }
            if failed > 0 {
                HStack(spacing: 6) {
                    Text("\(failed.formatted()) unsubscribe\(failed == 1 ? "" : "s") didn't work.").foregroundStyle(.secondary)
                    Button("Show") { app.show(.unsubscribe) }.buttonStyle(.link)
                }
                .font(.callout)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) {
            chosen = min(current + 1, goals.count - 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            chosen = max(0, current - 1)
            return .handled
        }
        .onKeyPress(.return) {
            guard let job = goals[current].next, !(job.moves && service.moving != nil) else { return .ignored }
            job.run()
            return .handled
        }
    }

    // MARK: storage

    @ViewBuilder private func storage(_ s: Storage) -> some View {
        if let used = s.used, let limit = s.limit {
            Gauge(value: min(1, Double(used) / Double(limit))) {
                Text("\(bytes(used)) of \(bytes(limit)) used in the whole account, which may include more than email")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .gaugeStyle(.accessoryLinearCapacity)
            .tint(blue)
        }
    }
}

struct QuestCard: View {
    let goal: HomeView.Goal
    let chosen: Bool
    let busy: Bool

    private var isComplete: Bool { goal.quest?.isComplete == true }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: isComplete ? "checkmark.seal.fill" : goal.icon)
                .font(.title2).foregroundStyle(isComplete ? Color.green : .accentColor)
                .symbolEffect(.bounce, value: goal.quest?.level)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(goal.title).font(.headline)
                    Spacer()
                    if let q = goal.quest {
                        Text(isComplete ? "Complete" : "Level \(q.level) of \(Quest.levels)").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                if let q = goal.quest {
                    ProgressView(value: q.progress).tint(isComplete ? .green : .accentColor).accessibilityLabel(goal.title)
                }
                Text(goal.score).font(.callout).monospacedDigit()
                if let job = goal.next {
                    Text(job.note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let job = goal.next {
                Group {
                    if chosen {
                        Button(job.button, action: job.run).buttonStyle(.borderedProminent)
                    } else {
                        Button(job.button, action: job.run)
                    }
                }
                .controlSize(.large)
                .disabled(job.moves && busy)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        .overlay { if chosen { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 1.5) } }
    }
}
