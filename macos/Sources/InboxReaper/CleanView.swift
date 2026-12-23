import ReaperCore
import SwiftUI

extension Tier {
    var color: Color { self == .high ? .red : self == .medium ? .orange : .green }
}

struct TierLabel: View {
    var tier: Tier
    var count: Int?
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tier.color).frame(width: 7, height: 7)
            Text(count.map { "\($0)" } ?? tier.rawValue).monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("\(tier.rawValue) risk")
        .accessibilityLabel("\(count.map { "\($0) " } ?? "")\(tier.rawValue) risk")
    }
}

struct CleanView: View {
    let service: ReviewService
    let goTrain: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            JobBanner(service: service)
            if service.combiner == nil {
                Notice(
                    icon: "graduationcap",
                    text: "The AI reads almost every email until you train this account on your own choices. Training makes scans cheaper."
                ) { Button("Train", action: goTrain) }
            }
            if let b = service.openBatch {
                ReviewView(service: service, page: b).id(b.id)
            } else {
                StartView(service: service)
            }
        }
        .navigationTitle("Clean Up")
        .toolbar { ToolbarItem(placement: .navigation) { Pager(service: service) } }
    }
}

/// Moves through the INBOX a page at a time, oldest emails first.
struct Pager: View {
    let service: ReviewService

    var body: some View {
        let pages = service.pages
        let now = service.number(service.openID)
        let size = max(1, service.config.batchSize)
        let left = service.unscanned.map { ($0 + size - 1) / size }
        let total = left.map { pages.count + $0 }
        HStack(spacing: 6) {
            Button("Previous Page", systemImage: "chevron.left") { go(now - 1) }
                .disabled(now <= 1)
                .keyboardShortcut("[")
            Menu("Page \(now)" + (total.map { " of \(max($0, now))" } ?? "")) {
                ForEach(Array(pages.enumerated()), id: \.element.id) { i, p in
                    Button("Page \(i + 1)  \(status(p))") { service.show(p.id) }
                }
            }
            .fixedSize()
            .disabled(pages.isEmpty)
            Button("Next Page", systemImage: "chevron.right") { go(now + 1) }
                .disabled(now > pages.count || (now == pages.count && left == 0))
                .keyboardShortcut("]")
        }
        .monospacedDigit()
    }

    private func go(_ n: Int) {
        let pages = service.pages
        service.show(pages.indices.contains(n - 1) ? pages[n - 1].id : nil)
    }

    private func status(_ p: Batch) -> String {
        switch p.status {
        case .dryRun: "scanning"
        case .deleting: "deleting"
        case .done: "done, \(p.deleted.formatted()) deleted"
        default: "\(p.proposed.formatted()) to review"
        }
    }
}

struct Notice<Action: View>: View {
    var icon: String
    var text: String
    @ViewBuilder var action: Action
    var body: some View {
        HStack {
            Label(text, systemImage: icon).fixedSize(horizontal: false, vertical: true)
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
        VStack(spacing: 0) {
            if let job = service.job {
                HStack(spacing: 12) {
                    if job.failed {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    } else if !job.running {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    details(job)
                    Spacer()
                    if job.running {
                        if job.kind != .delete { Button("Stop") { service.stop() } }
                    } else {
                        Button("Dismiss", systemImage: "xmark") { service.dismissJob() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5))
            }
            if let job = service.prefetchJob, job.running || job.failed {
                HStack(spacing: 12) {
                    details(job)
                    Spacer()
                    if job.running { Button("Stop") { service.stopPrefetch() } }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder private func details(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if job.running {
                if let f = app.modelDownload {
                    ProgressView(value: f) { Text("Getting the on-device model ready").font(.caption) }
                } else if let p = job.progress, p.total > 0 {
                    ProgressView(value: Double(p.processed), total: Double(p.total))
                    Text(line(job, p)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        }
    }

    private func line(_ job: Job, _ p: RunProgress) -> String {
        var parts = ["\(p.processed.formatted()) of \(p.total.formatted())"]
        if job.kind == .dryRun {
            parts.append("\(p.deletes.formatted()) to delete")
            if p.rate > 0, p.processed > 20 {
                let left = Duration.seconds(Double(p.total - p.processed) / p.rate)
                parts.append("about \(left.formatted(.units(allowed: [.hours, .minutes, .seconds], maximumUnitCount: 1))) left")
            }
            if p.cost > 0 { parts.append("\(p.cost.formatted(.currency(code: "USD"))) of Claude so far") }
        }
        return parts.joined(separator: " · ")
    }
}

/// The page after the last scanned one.
struct StartView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService

    var body: some View {
        let done = service.pages.filter { $0.status == .done }
        let deleted = done.reduce(0) { $0 + $1.deleted }
        ContentUnavailableView {
            Label(service.unscanned == 0 ? "You've reached the end" : "Not scanned yet", systemImage: "tray.full")
        } description: {
            VStack(spacing: 8) {
                if let left = service.unscanned { Text("\(left.formatted()) emails left to look at. \(deleted.formatted()) deleted so far.") }
                if service.unscanned != 0 {
                    Text("Scanning suggests which emails to delete, oldest first. Nothing leaves your INBOX until you confirm it.")
                    switch service.config.plan {
                    case .local: Text("A model on this Mac reads the ones nothing else can decide, about one a second.")
                    case .claude: Text("Claude Sonnet reads the ones nothing else can decide. Expect roughly $5 to $8 for 2,000 emails.")
                    case .off: EmptyView()
                    }
                }
            }
        } actions: {
            if service.unscanned != 0 {
                Button("Scan \(service.config.batchSize.formatted()) Emails") {
                    app.attempt { try service.scanNextPage(service.config.batchSize) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(service.isBusy || service.isScanningNewPage)
                SettingsLink { Text("AI and Page Size…") }
            }
        }
    }
}

enum Grouping: String, CaseIterable, Identifiable {
    case sender = "Sender"
    case category = "Category"
    case tier = "Risk"
    case none = "None"
    var id: String { rawValue }
}

enum Show: String, CaseIterable, Identifiable {
    case all = "All"
    case undecided = "Undecided"
    case delete = "Delete"
    case keep = "Don't Delete"
    var id: String { rawValue }
}

struct ItemGroup: Identifiable {
    var id: String
    var title: String
    var items: [ReviewItem]
}

struct ReviewView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService
    let page: Batch

    @State private var grouping = Grouping.sender
    @State private var show = Show.all
    @State private var search = ""
    @State private var node = "op:delete"
    @State private var showFlow = true
    @State private var showKept = false
    @State private var expanded: Set<String> = []
    @State private var selection: Set<String> = []
    @State private var confirming = false
    @State private var rescanning = false

    private var visible: [ReviewItem] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return service.items.filter { i in
            guard i.path.contains(node) else { return false }
            if !q.isEmpty, !"\(i.row.sender) \(i.row.subject)".localizedCaseInsensitiveContains(q) { return false }
            switch show {
            case .all: return true
            case .undecided: return i.row.isDelete && service.marks[i.id] == nil
            case .delete: return service.marks[i.id] == .delete
            case .keep: return service.marks[i.id] == .keep
            }
        }
    }

    private func groups(_ items: [ReviewItem]) -> [ItemGroup] {
        func key(_ i: ReviewItem) -> (String, String) {
            switch grouping {
            case .sender: (i.address, i.name == i.address ? i.address : "\(i.name)  \(i.address)")
            case .category: (i.category, i.category.capitalized)
            case .tier: i.row.isDelete ? (i.tier.rawValue, "\(i.tier.rawValue) risk") : ("kept", "Kept")
            case .none: ("all", "All emails")
            }
        }
        var out: [String: ItemGroup] = [:]
        for i in items {
            let (k, t) = key(i)
            out[k, default: ItemGroup(id: k, title: t, items: [])].items.append(i)
        }
        return out.values.map { g in
            var g = g
            g.items.sort { ($1.score, $0.age) < ($0.score, $1.age) }
            return g
        }
        .sorted { a, b in
            let (x, y) = (a.items[0].score, b.items[0].score)
            return x != y ? x > y : a.items.count != b.items.count ? a.items.count > b.items.count : a.id < b.id
        }
    }

    var body: some View {
        let items = visible
        let groups = groups(items)
        VStack(spacing: 0) {
            if showFlow {
                FlowChart(items: service.items, marks: service.marks, showKept: showKept, selected: $node)
                    .frame(height: 250)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                Divider()
            }
            controls(items)
            Divider()
            list(groups)
            Divider()
            footer
        }
        .searchable(text: $search, prompt: "Sender or subject")
        .toolbar {
            Toggle("Flow Chart", systemImage: "chart.bar.xaxis", isOn: $showFlow).help("Show or hide the flow chart")
            Toggle("Kept Emails", systemImage: "tray", isOn: $showKept)
                .help("Include kept emails in the flow chart")
                .onChange(of: showKept) { if !showKept, node.hasPrefix("k:") || node == "op:keep" || node == "all" { node = "op:delete" } }
        }
    }

    private func controls(_ items: [ReviewItem]) -> some View {
        let open = items.filter { $0.row.isDelete && service.marks[$0.id] == nil }
        let risky = open.filter { $0.tier == .high }.count
        let deletable = items.filter { $0.row.isDelete && service.marks[$0.id] != .keep }
        return HStack {
            Picker("Group by", selection: $grouping) { ForEach(Grouping.allCases) { Text($0.rawValue).tag($0) } }
                .fixedSize()
            Picker("Show", selection: $show) { ForEach(Show.allCases) { Text($0.rawValue).tag($0) } }
                .fixedSize()
            Text("\(items.count.formatted()) emails").foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Menu("Mark These") {
                if risky > 0, risky < open.count {
                    Button("Delete All but \(risky) High-Risk") {
                        service.mark(open.filter { $0.tier != .high }.map(\.id), .delete, bulk: true)
                    }
                }
                Button("Delete All \(deletable.count)") { service.mark(deletable.map(\.id), .delete, bulk: true) }
                Button("Don't Delete Any") { service.mark(items.map(\.id), .keep) }
                Divider()
                Button("Clear Marks") { service.mark(items.map(\.id), nil) }
            }
            .fixedSize()
            .disabled(!service.canMark || !items.contains { $0.row.isDelete })
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func list(_ groups: [ItemGroup]) -> some View {
        List(selection: $selection) {
            ForEach(groups) { g in
                if grouping != .none {
                    GroupRow(service: service, group: g, isOpen: expanded.contains(g.id)) { toggle(g.id) }
                        .tag("group:" + g.id)
                }
                if grouping == .none || expanded.contains(g.id) { ForEach(g.items) { row($0) } }
            }
        }
        .listStyle(.inset)
        .overlay {
            if groups.isEmpty {
                ContentUnavailableView(
                    page.status == .dryRun ? "Nothing yet" : "Nothing here", systemImage: "tray",
                    description: Text(page.status == .dryRun ? "Proposed deletes appear as they're decided." : "No emails match these filters."))
            }
        }
        .onKeyPress("d") { press(.delete, groups) }
        .onKeyPress("k") { press(.keep, groups) }
        .onKeyPress("u") { press(nil, groups) }
        .onKeyPress(.rightArrow) { open(true) }
        .onKeyPress(.leftArrow) { open(false) }
    }

    private func row(_ i: ReviewItem) -> some View {
        EmailRow(service: service, item: i, showSender: grouping != .sender)
            .padding(.leading, grouping == .none ? 0 : 72)
            .tag(i.id)
    }

    private func toggle(_ id: String) {
        if expanded.remove(id) == nil { expanded.insert(id) }
    }

    /// Opens or closes the selected groups, as in Finder's list view.
    private func open(_ isOpen: Bool) -> KeyPress.Result {
        let ids = selection.filter { $0.hasPrefix("group:") }.map { String($0.dropFirst(6)) }
        guard !ids.isEmpty else { return .ignored }
        if isOpen { expanded.formUnion(ids) } else { expanded.subtract(ids) }
        return .handled
    }

    private func press(_ mark: Mark?, _ groups: [ItemGroup]) -> KeyPress.Result {
        guard !selection.isEmpty else { return .ignored }
        var uids = selection.filter { !$0.hasPrefix("group:") }
        for g in groups where selection.contains("group:" + g.id) { uids.formUnion(g.items.map(\.id)) }
        service.mark(Array(uids), mark)
        return .handled
    }

    private var footer: some View {
        let proposed = service.items.lazy.filter(\.row.isDelete).count
        let marked = service.markedForDelete.count
        let spared = service.marks.count - marked
        return HStack(spacing: 16) {
            if page.status != .done {
            Text("\(marked.formatted()) to delete").foregroundStyle(marked > 0 ? .primary : .secondary)
            Text("\(spared.formatted()) not to delete").foregroundStyle(.secondary)
            Text("\((proposed - marked - spared).formatted()) undecided, kept").foregroundStyle(.secondary)
            }
            if let a = service.items.map(\.row.date).min(), let z = service.items.map(\.row.date).max() {
                Text(a..<max(a, z), format: .interval.month().year()).foregroundStyle(.secondary)
            }
            Spacer()
            if service.canMark {
                Text("D delete, K keep, U clear").font(.caption).foregroundStyle(.tertiary)
            }
            if page.status == .done {
                Text("Page done, \(page.deleted.formatted()) deleted").foregroundStyle(.secondary)
            } else {
                Button("Scan Again…") { rescanning = true }
                    .help("Decide this page's emails afresh")
                    .disabled(page.status != .ready || service.isBusy)
                Button(marked == 0 ? "Keep All…" : "Delete \(marked.formatted())…", role: marked == 0 ? nil : .destructive) {
                    confirming = true
                }
                .buttonStyle(.borderedProminent)
                .tint(marked == 0 ? .gray : .red)
                .disabled(page.status != .ready || service.isBusy)
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .confirmationDialog(
            marked == 0 ? "Keep every email on this page?" : "Move \(marked.formatted()) emails to Trash?",
            isPresented: $confirming
        ) {
            Button(marked == 0 ? "Keep All" : "Move to Trash", role: marked == 0 ? nil : .destructive) {
                app.attempt { try service.deleteMarked() }
            }
        } message: {
            Text(
                marked == 0
                    ? "This finishes the page."
                    : "Everything else on this page stays, and the page is finished. Your mail provider empties Trash on its own schedule, usually after 30 days.")
        }
        .confirmationDialog("Scan this page again?", isPresented: $rescanning) {
            Button("Scan Again") { app.attempt { try service.rescanPage() } }
        } message: {
            Text("Your marks on this page are cleared once the new scan finishes. Saved AI answers are reused, and new ones cost the same as a first scan.")
        }
    }
}

struct GroupRow: View {
    let service: ReviewService
    let group: ItemGroup
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        let deletes = group.items.filter(\.row.isDelete)
        let marked = deletes.filter { service.marks[$0.id] == .delete }.count
        let spared = deletes.filter { service.marks[$0.id] == .keep }.count
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 18, height: 20).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? "Hide emails" : "Show emails")
            Text(group.items.count.formatted()).fontWeight(.semibold).monospacedDigit()
                .frame(minWidth: 34, alignment: .trailing)
            Text(group.title).lineLimit(1).truncationMode(.middle)
            Spacer()
            ForEach(Tier.allCases, id: \.self) { t in
                let n = deletes.filter { $0.tier == t }.count
                if n > 0 { TierLabel(tier: t, count: n) }
            }
            if !deletes.isEmpty, service.openBatch?.status != .done {
                MarkButtons(
                    mark: marked == deletes.count ? .delete : spared == deletes.count ? .keep : nil,
                    enabled: service.canMark
                ) { service.mark(deletes.map(\.id), $0, bulk: true) }
            }
        }
        .padding(.vertical, 3)
        // Keeps each button its own element for VoiceOver
        .accessibilityElement(children: .contain)
    }
}

struct EmailRow: View {
    let service: ReviewService
    let item: ReviewItem
    let showSender: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.row.subject.isEmpty ? "(no subject)" : item.row.subject).lineLimit(2)
                if showSender { Text(item.row.sender).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                HStack(spacing: 8) {
                    if item.row.isDelete { TierLabel(tier: item.tier) }
                    Text(([item.row.isDelete ? nil : "kept"] + [item.reason] + item.points.map(\.why)).compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1)
                        .help(item.points.map { "\($0.points > 0 ? "+" : "")\($0.points) \($0.why)" }.joined(separator: "\n"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(item.row.date, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if item.row.isDelete, service.openBatch?.status != .done {
                MarkButtons(mark: service.marks[item.id], enabled: service.canMark) { service.mark([item.id], $0) }
            }
        }
        .padding(.vertical, 3)
        // Keeps each button its own element for VoiceOver
        .accessibilityElement(children: .contain)
    }
}

/// Delete / Don't Delete; clicking the active one clears it.
struct MarkButtons: View {
    var mark: Mark?
    var enabled: Bool
    var set: (Mark?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            button("Delete", "trash", .delete, .red)
            button("Don't Delete", "hand.raised", .keep, .blue)
        }
        .disabled(!enabled)
    }

    private func button(_ title: String, _ icon: String, _ value: Mark, _ color: Color) -> some View {
        let on = mark == value
        return Button { set(on ? nil : value) } label: {
            Image(systemName: on ? icon + ".fill" : icon)
                .foregroundStyle(on ? color : .secondary)
                .frame(width: 26, height: 20)
                .background(on ? color.opacity(0.15) : .clear, in: .rect(cornerRadius: 5))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
