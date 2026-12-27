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
            Label("\(n.formatted()) email\(n == 1 ? "" : "s") moved to Trash so far", systemImage: "trash").monospacedDigit()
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

    // MARK: tasks

    struct Job: Identifiable {
        var number: String
        var unit: String
        var title: String
        var note: String
        var button: String
        var moves = false
        var run: () -> Void
        var id: String { title }
    }

    /// In order of how much future mail they stop.
    private func jobs(_ d: Dashboard) -> [Job] {
        var out: [Job] = []
        if d.waiting > 0 {
            let daily = d.waitingPerDay >= 0.1
            out.append(Job(
                number: daily ? "−\(number(d.waitingPerDay))" : d.waiting.formatted(), unit: daily ? "a day" : "emails", title: Self.stop,
                note: "Moves the \(d.waiting.formatted()) waiting to Trash, then new ones as they arrive while the app is open.",
                button: "Move \(d.waiting.formatted()) and Keep Doing It", moves: true
            ) { confirm(d.waiting) { service.deletesByItself = true } })
        }
        if d.loudestMatter {
            out.append(Job(
                number: number(d.loudestPerDay), unit: "a day",
                title: d.loudest.count == 1 ? "Decide your loudest sender" : "Decide your \(d.loudest.count) loudest senders",
                note: "One key each: delete or always keep. You're back here after the last one.", button: "Decide \(d.loudest.count.formatted())"
            ) { app.show(.senders, .init(senders: d.loudest)) })
        }
        if !service.clearing.isEmpty {
            out.append(Job(
                number: service.clearing.count.formatted(), unit: "to go", title: "Clearing old clutter",
                note: "Moving to Trash in parts of 500. Keep the app open. Stop leaves the rest in your inbox; each part can be undone on the Decided page.",
                button: "Stop"
            ) { service.stopClearing() })
        } else if !d.clutter.isEmpty {
            out.append(Job(
                number: d.clutter.count.formatted(), unit: "emails", title: "Clear old clutter",
                note: "Old delivery updates and calendar reminders, and safe suggestions from senders silent for a year. Leaves out receipts, statements and mail from people. It won't change what arrives.",
                button: "Move to Trash", moves: true
            ) { confirm(d.clutter.count) { app.attempt { try service.clearClutter() } } })
        }
        let biggest = service.board.biggest
        if let s = service.storage, !biggest.isEmpty {
            let archived = biggest.count(where: \.isArchived)
            let covered = service.size(service.board.waiting) + service.size(d.clutter)
            out.append(Job(
                number: bytes(service.size(biggest)), unit: "to pick from", title: "Free up storage",
                note: "Your \(biggest.count.formatted()) biggest emails\(archived > 0 ? ", \(archived.formatted()) of them archived" : ""). Your inbox holds \(bytes(s.inbox)). " + (s.archiveNote ?? "")
                    + (covered > 0 ? "Deleting what's above frees another \(bytes(covered)). " : "") + "Space comes back once Trash is emptied.",
                button: "Pick From Biggest"
            ) { app.show(.senders, .init(pile: SendersView.biggest)) })
        }
        return out
    }

    @ViewBuilder private func tasks(_ d: Dashboard) -> some View {
        let jobs = jobs(d)
        let current = min(chosen, max(0, jobs.count - 1))
        VStack(alignment: .leading, spacing: 10) {
            if service.unscanned == 0, d.waiting == 0, !d.loudestMatter, d.clutter.isEmpty {
                Label("You're done. Nothing else here would noticeably cut your mail.", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
            }
            ForEach(Array(jobs.enumerated()), id: \.element.id) { i, job in
                TaskCard(job: job, chosen: i == current, busy: service.moving != nil).onTapGesture { chosen = i }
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
            chosen = min(current + 1, max(0, jobs.count - 1))
            return .handled
        }
        .onKeyPress(.upArrow) {
            chosen = max(0, current - 1)
            return .handled
        }
        .onKeyPress(.return) {
            guard jobs.indices.contains(current), !(jobs[current].moves && service.moving != nil) else { return .ignored }
            jobs[current].run()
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

struct TaskCard: View {
    let job: HomeView.Job
    let chosen: Bool
    let busy: Bool

    var body: some View {
        HStack(spacing: 16) {
            VStack(spacing: 0) {
                Text(job.number).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                Text(job.unit).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 92)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.title).font(.headline)
                Text(job.note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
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
        .padding(.vertical, 12)
        .padding(.trailing, 14)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        .overlay { if chosen { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 1.5) } }
    }
}
