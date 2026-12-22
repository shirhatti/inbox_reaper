import ReaperCore
import ReaperMLX
import SwiftUI

struct UnsubscribeView: View {
    let service: ReviewService
    @State private var senders: [UnsubscribeSender] = []

    var body: some View {
        VStack(spacing: 0) {
            Text("Senders of emails you deleted, most emails first. Links open only when you click them. Unsubscribe only from senders you recognize.")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            Divider()
            List(senders) { s in
                HStack {
                    Text(s.count.formatted()).monospacedDigit().fontWeight(.semibold).frame(minWidth: 34, alignment: .trailing)
                    Text(s.sender).lineLimit(1)
                    Spacer()
                    ForEach(s.links.https.prefix(1), id: \.self) { link($0, "Unsubscribe Page") }
                    if s.links.https.isEmpty { ForEach(s.links.mailto.prefix(1), id: \.self) { link($0, "Unsubscribe Email") } }
                }
                .padding(.vertical, 2)
            }
            .overlay {
                if senders.isEmpty {
                    ContentUnavailableView("No senders yet", systemImage: "envelope", description: Text("Senders of emails you delete appear here."))
                }
            }
        }
        .navigationTitle("Unsubscribe")
        .task(id: service.pages.map(\.deleted).reduce(0, +)) {
            senders = UnsubscribeSender.list(
                service.pages.filter { $0.deleted > 0 }.flatMap { service.rows($0.id, "deleted.jsonl").filter(\.isDelete) })
        }
    }

    @ViewBuilder private func link(_ s: String, _ title: String) -> some View {
        if let url = URL(string: s) { Link(title, destination: url).help(s) }
    }
}

struct TrainView: View {
    @Environment(AppModel.self) private var app
    let service: ReviewService
    @State private var count = 100
    @State private var index = 0
    @State private var lifetime = Lifetime.forever
    @State private var category = "other"
    @State private var loss = Loss.none
    @State private var note = ""
    @FocusState private var focused: Bool

    var body: some View {
        let labelled = service.labelled
        let keeps = labelled.filter { $0.action == .keep }.count
        VStack(spacing: 0) {
            JobBanner(service: service)
            HStack {
                TextField("Sample", value: $count, format: .number).frame(width: 70).labelsHidden()
                Button("Sample More Emails") { app.attempt { try service.sample(count) } }.disabled(service.isBusy)
                Spacer()
                Text("\(labelled.count) of \(service.samples.count) labelled: \(keeps) keep, \(labelled.count - keeps) delete")
                    .foregroundStyle(.secondary).monospacedDigit()
                Button("Train") { app.attempt { try service.train() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!service.canTrain || service.isBusy)
                    .help("Needs at least \(ReviewService.minEach) keeps and \(ReviewService.minEach) deletes")
            }
            .padding(12)
            if let c = service.combiner {
                Text(summary(c)).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .bottom], 12)
            }
            Divider()
            if service.samples.indices.contains(index) {
                labeller(service.samples[index])
            } else {
                ContentUnavailableView(
                    service.samples.isEmpty ? "No sample yet" : "All labelled", systemImage: "graduationcap",
                    description: Text(
                        service.samples.isEmpty
                            ? "Sample some emails, then label each one Keep or Delete. The combiner learns from your labels. Sampling doesn't mark anything as read."
                            : "Sample more emails, or train the combiner."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Train")
        .onAppear { next(from: 0) }
        .onChange(of: service.samples.count) { if !service.samples.indices.contains(index) { next(from: 0) } }
    }

    private func summary(_ c: Combiner) -> String {
        var s = "Combiner trained on \(c.trainedOn) emails"
        if let d = c.generatedAt.flatMap(Stamp.parse) { s += " on \(d.formatted(date: .abbreviated, time: .omitted))" }
        if let m = c.metrics["contested_share"] { s += ". It decides \((1 - m).formatted(.percent.precision(.fractionLength(0)))) of its training emails and leaves the rest to the AI" }
        return s + "."
    }

    private func labeller(_ s: Sample) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.email.subject.isEmpty ? "(no subject)" : s.email.subject).font(.headline)
                    Text(s.email.sender)
                    Text(s.email.date, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary)
                    if !s.email.attachments.isEmpty {
                        Label(s.email.attachments.joined(separator: ", "), systemImage: "paperclip").foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
                Spacer()
                Text("\(index + 1) of \(service.samples.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            ScrollView {
                Text(TextUtils.compactURLs(s.email.body)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Picker("Useful for", selection: $lifetime) { ForEach(Lifetime.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
                Picker("Category", selection: $category) { ForEach(EmailLabel.categories, id: \.self) { Text($0.capitalized).tag($0) } }
                Picker("If deleted by mistake", selection: $loss) {
                    Text("Fine").tag(Loss.none)
                    Text("Annoying").tag(Loss.annoying)
                    Text("Bad").tag(Loss.bad)
                }
            }
            .fixedSize()
            HStack {
                Button("Keep (K)") { save(s, .keep) }
                Button("Delete (D)") { save(s, .delete) }.tint(.red)
                Button("Skip (S)") { move(1) }
                Button("Back (←)") { move(-1) }.disabled(index == 0)
                TextField("Note", text: $note)
                if let l = service.labels[s.uid] { Text("Labelled \(l.action.rawValue)").foregroundStyle(.secondary) }
            }
        }
        .padding(16)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress("k") { save(s, .keep) }
        .onKeyPress("d") { save(s, .delete) }
        .onKeyPress("s") { move(1) }
        .onKeyPress(.leftArrow) { move(-1) }
    }

    @discardableResult private func save(_ s: Sample, _ action: Decision) -> KeyPress.Result {
        app.attempt {
            try service.label(EmailLabel(uid: s.uid, action: action, lifetime: lifetime, category: category, loss: loss, note: note))
            next(from: index + 1)
        }
        return .handled
    }

    /// The first unlabelled sample at or after `start`.
    private func next(from start: Int) {
        let s = service.samples
        go(s.indices.first { $0 >= start && service.labels[s[$0].uid] == nil } ?? s.count)
    }

    @discardableResult private func move(_ by: Int) -> KeyPress.Result {
        go(min(max(0, index + by), service.samples.count))
        return .handled
    }

    private func go(_ i: Int) {
        index = i
        let l = service.samples.indices.contains(i) ? service.labels[service.samples[i].uid] : nil
        lifetime = l?.lifetime ?? .forever
        category = l?.category ?? "other"
        loss = l?.loss ?? .none
        note = l?.note ?? ""
        focused = true
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Accounts", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("AI", systemImage: "sparkles") { AISettings() }
            Tab("Always Keep", systemImage: "hand.raised") { KeepSettings() }
        }
        .frame(width: 560, height: 420)
    }
}

struct AccountSettings: View {
    @Environment(AppModel.self) private var app
    @State private var address = ""
    @State private var provider = Provider.gmail

    var body: some View {
        Form {
            Section("Accounts") {
                ForEach(app.accounts, id: \.self) { a in
                    LabeledContent(a) {
                        Button(Accounts.isSignedIn(a) ? "Sign In Again" : "Sign In") {
                            app.signIn(a, provider: Provider(email: a) ?? app.service?.config.provider ?? provider)
                        }
                        .disabled(app.signingIn != nil)
                    }
                }
            }
            Section("Add an account") {
                TextField("Email address", text: $address)
                    .onChange(of: address) { if let p = Provider(email: address) { provider = p } }
                Picker("Provider", selection: $provider) {
                    Text("Gmail").tag(Provider.gmail)
                    Text("Outlook").tag(Provider.outlook)
                }
                Button("Sign In…") { app.signIn(address, provider: provider) }
                    .disabled(!address.contains("@") || app.signingIn != nil)
            }
            if let e = app.signingIn {
                Section {
                    if let c = app.deviceCode {
                        LabeledContent("Enter this code at \(c.url)") {
                            Text(c.code).font(.title3.monospaced()).textSelection(.enabled)
                        }
                    }
                    LabeledContent("Waiting for you to sign in to \(e) in your browser") {
                        Button("Cancel") { app.cancelSignIn() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct AISettings: View {
    @Environment(AppModel.self) private var app
    @State private var key = ""
    @State private var hasKey = Accounts.hasClaudeKey

    var body: some View {
        Form {
            if let service = app.service {
                @Bindable var service = service
                Section {
                    Picker("Who decides", selection: $service.config.plan) {
                        ForEach(AIPlan.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Model on this Mac", selection: $service.config.localModel) {
                        ForEach(LocalModel.choices, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .disabled(!service.config.plan.usesLocal)
                    TextField("Emails per page", value: $service.config.batchSize, format: .number)
                    Toggle("Scan the next page while I review", isOn: $service.config.prefetch)
                } header: {
                    Text(service.email)
                } footer: {
                    Text("The AI reads only emails that the rules and your trained combiner can't decide. On this Mac, nothing leaves the computer; a model is downloaded the first time you use it. With Claude, the subject, sender and start of those emails go to Anthropic. A page of 2,000 has cost about $9 to $13.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Claude API key") {
                SecureField(hasKey ? "Replace the saved key" : "Key", text: $key)
                Button("Save in Keychain") {
                    app.attempt {
                        try Accounts.setClaudeKey(key)
                        key = ""
                        hasKey = true
                    }
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .formStyle(.grouped)
    }
}

struct KeepSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Form {
            if let service = app.service {
                Section {
                    ListField(title: "Words", prompt: "lease, visa", values: Bindable(service).config.keywords)
                    ListField(title: "Sender domains", prompt: "mybank.com, school.edu", values: Bindable(service).config.whitelist)
                } header: {
                    Text(service.email)
                } footer: {
                    Text("Emails containing these words, or from these domains, are always kept. So are emails with PDF or Word attachments. Separate entries with commas.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct ListField: View {
    var title: String
    var prompt: String
    @Binding var values: [String]
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: Text(prompt), axis: .vertical)
            .focused($focused)
            .onAppear { text = values.joined(separator: ", ") }
            .onChange(of: text) {
                values = text.split(whereSeparator: { $0 == "," || $0.isNewline })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
    }
}
