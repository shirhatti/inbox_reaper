import AppKit
import ReaperCore
import ReaperMLX
import SwiftUI

struct UnsubscribeView: View {
    let service: ReviewService
    @State private var senders: [UnsubscribeSender] = []
    /// Waiting for permission to email this sender.
    @State private var asking: UnsubscribeSender?
    @State private var remember = false
    @State private var selection: String?
    @FocusState private var focused: Bool
    @Environment(\.openURL) private var openURL
    /// Senders whose page you opened, latest last: each waits for you to say it's done.
    @State private var visited: [String] = []
    /// Titles of the closed sections, one a line.
    @AppStorage("unsubscribeCollapsed") private var collapsed = ""

    private func isOpen(_ g: Group) -> Bool { !collapsed.components(separatedBy: "\n").contains(g.title) }
    private func toggle(_ g: Group) {
        var titles = Set(collapsed.components(separatedBy: "\n").filter { !$0.isEmpty })
        if titles.remove(g.title) == nil { titles.insert(g.title) }
        collapsed = titles.sorted().joined(separator: "\n")
    }

    private struct Group: Identifiable {
        var title: String
        var note: String
        var senders: [UnsubscribeSender]
        var id: String { title }
    }

    private var groups: [Group] {
        func pick(_ title: String, _ note: String = "", _ belongs: (UnsubscribeState) -> Bool) -> Group {
            Group(title: title, note: note, senders: senders.filter { belongs($0.state) })
        }
        return [
            pick("Unsubscribing") { $0 == .sending },
            pick("Didn't work") { if case .failed = $0 { true } else { false } },
            pick("Not unsubscribed yet") { $0 == .ready },
            pick("Held back", "You might miss other mail from these senders, so the app leaves them to you.") {
                if case .held = $0 { true } else { false }
            },
            pick("Unsubscribed", "It can take a few days for emails to stop.") { $0 == .done || $0 == .emailed },
            pick("Can't be done automatically", "These senders want an email, or a visit to their web page.") { $0 == .manual },
        ].filter { !$0.senders.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Headings are rows: a pinned one can go stale, and name the wrong result
            List(selection: $selection) {
                ForEach(groups) { g in
                    HStack {
                        Button { withAnimation { toggle(g) } } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(isOpen(g) ? 90 : 0))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(g.title) (\(g.senders.count.formatted()))").font(.headline)
                                    if isOpen(g), !g.note.isEmpty { Text(g.note).font(.callout).foregroundStyle(.secondary) }
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(isOpen(g) ? "Expanded" : "Collapsed")
                        if g.senders[0].state == .ready, g.senders.count > 1 {
                            Button("Unsubscribe All") { service.unsubscribe(g.senders) }
                        }
                    }
                    .padding(.top, 10)
                    .tag(Self.heading + g.title)
                    if isOpen(g) { ForEach(g.senders) { row($0).tag($0.address) } }
                }
            }
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(.return) { onHeading { _ in true } == .handled ? .handled : onSelected(act) }
            .onKeyPress(.rightArrow) { onHeading { !isOpen($0) } }
            .onKeyPress(.leftArrow) { onHeading(isOpen) }
            .onKeyPress("u") { onSelected(act) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // Back from the browser: Return is all it takes
                guard let last = visited.last else { return }
                selection = last
                focused = true
            }
            .onKeyPress("m") { onSelected { if ![.done, .emailed, .sending].contains($0.state) { done($0) } } }
            KeyHints("↑↓ Choose", "←→ Close or open a section", "U Unsubscribe or open", "M I unsubscribed myself")
            .overlay {
                if senders.isEmpty {
                    ContentUnavailableView("No senders yet", systemImage: "envelope", description: Text("Senders of emails you delete appear here."))
                }
            }
        }
        .navigationTitle("Unsubscribe")
        .task(id: service.unsubscribeVersion) { senders = service.unsubscribeSenders() }
        .alert(
            "Let Inbox Reaper send emails for you?", isPresented: .init(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            presenting: asking
        ) { s in
            Button("Send") {
                if remember { service.sendsWithoutAsking = true }
                service.sendUnsubscribeEmail(s)
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { s in
            Text("This sends an email from \(service.email) to \(s.email?.shortTo ?? s.address), asking to unsubscribe. \(service.mayReachAPerson(s) ? "This may be a real person's inbox, not an automatic unsubscribe address. " : "")The wording comes from \(s.name)'s own unsubscribe link.\n\nSubject: \((s.email?.subject ?? "").prefix(80))")
        }
        .dialogSuppressionToggle("Don't ask again for this account", isSuppressed: $remember)
    }

    private func email(_ s: UnsubscribeSender) {
        remember = false
        Task { if await service.startUnsubscribeEmail(s) { asking = s } }
    }

    private static let heading = "heading "

    /// Opens or closes the chosen section, if it should change.
    private func onHeading(_ changes: (Group) -> Bool) -> KeyPress.Result {
        guard let g = groups.first(where: { Self.heading + $0.title == selection }) else { return .ignored }
        if changes(g) { withAnimation { toggle(g) } }
        return .handled
    }

    private func onSelected(_ run: (UnsubscribeSender) -> Void) -> KeyPress.Result {
        let rows = groups.filter(isOpen).flatMap(\.senders)
        guard let i = rows.firstIndex(where: { $0.address == selection }) else { return .ignored }
        run(rows[i])
        // It's about to change section: stay at this place in the list
        selection = i + 1 < rows.count ? rows[i + 1].address : i > 0 ? rows[i - 1].address : nil
        return .handled
    }

    private func visit(_ s: UnsubscribeSender, _ url: URL) {
        visited.removeAll { $0 == s.address }
        visited.append(s.address)
        openURL(url)
    }

    private func done(_ s: UnsubscribeSender) {
        visited.removeAll { $0 == s.address }
        service.markUnsubscribed(s)
    }

    /// What Return does: the row's first button, or Done once you've been to its page.
    private func act(_ s: UnsubscribeSender) {
        switch s.state {
        case .sending, .done, .emailed: break
        case .ready, .held: service.unsubscribe([s])
        case .failed where s.canSend: service.unsubscribe([s])
        case .failed, .manual: if visited.contains(s.address) { done(s) } else if let url = s.page { visit(s, url) } else if s.email != nil { email(s) }
        }
    }

    private func row(_ s: UnsubscribeSender) -> some View {
        HStack(spacing: 10) {
            icon(s.state).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name).lineLimit(1)
                Text(detail(s)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            .help(s.address)
            Spacer()
            switch s.state {
            case .sending, .done, .emailed: EmptyView()
            case .ready, .held: Button("Unsubscribe") { service.unsubscribe([s]) }
            case .failed:
                if s.canSend { Button("Try Again") { service.unsubscribe([s]) } }
                page(s)
            case .manual: page(s)
            }
            if visited.contains(s.address) {
                Button("Not Done") { visited.removeAll { $0 == s.address } }
                Button("Done", systemImage: "checkmark") { done(s) }.buttonStyle(.borderedProminent)
                    .help("You unsubscribed on their page (Return)")
            } else if s.page != nil, isLeft(s) {
                Button("Mark as Unsubscribed", systemImage: "checkmark.circle") { done(s) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("I unsubscribed myself (M)")
            }
        }
        .padding(.vertical, 2)
        .listRowBackground(visited.contains(s.address) ? Color.accentColor.opacity(0.15) : nil)
        .contextMenu {
            if ![.done, .emailed, .sending].contains(s.state) {
                Button("Mark as Unsubscribed") { done(s) }
            }
        }
    }

    /// Only you can finish this one.
    private func isLeft(_ s: UnsubscribeSender) -> Bool {
        switch s.state {
        case .failed, .manual: true
        default: false
        }
    }

    private func detail(_ s: UnsubscribeSender) -> String {
        switch s.state {
        case .failed(let why), .held(let why): why
        case .sending: "Unsubscribing…"
        case .emailed: "Asked by email"
        default: s.address
        }
    }

    @ViewBuilder private func icon(_ state: UnsubscribeState) -> some View {
        switch state {
        case .sending: ProgressView().controlSize(.small)
        case .done, .emailed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Unsubscribed")
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Didn't work")
        case .held: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityLabel("Held back")
        case .ready, .manual: Image(systemName: "envelope").foregroundStyle(.secondary).accessibilityLabel("Not unsubscribed")
        }
    }

    @ViewBuilder private func page(_ s: UnsubscribeSender) -> some View {
        if let url = s.page {
            Button("Open Page") { visit(s, url) }.buttonStyle(.link).help(url.absoluteString)
        } else if let mail = s.email {
            Button("Send Email") { email(s) }
            .help("Sends an unsubscribe email to \(mail.shortTo)")
        }
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Accounts", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("Cleanup", systemImage: "trash") { CleanupSettings() }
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
    @State private var password = ""

    var body: some View {
        Form {
            Section("Accounts") {
                ForEach(app.accounts, id: \.self) { a in
                    LabeledContent(a) {
                        Button(Accounts.isSignedIn(a) ? "Sign In Again" : "Sign In") {
                            let p = Provider(email: a)
                                ?? AccountFiles(home: AccountFiles.home, email: a).loadConfig(email: a).provider ?? provider
                            if p.usesAppPassword {
                                (address, provider) = (a, p)  // needs a password: fill in the form below
                            } else {
                                app.signIn(a, provider: p)
                            }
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
                    Text("AOL").tag(Provider.aol)
                }
                if provider.usesAppPassword {
                    SecureField("App password", text: $password)
                    Text("Your normal AOL password won't work here. In [AOL's account security page](https://login.aol.com/account/security), create an app password and paste it above. It's kept in your Mac's keychain.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Sign In") {
                        app.signIn(address, provider: provider, appPassword: password)
                        password = ""
                    }
                    .disabled(!address.contains("@") || password.isEmpty || app.signingIn != nil)
                } else {
                    Button("Sign In…") { app.signIn(address, provider: provider) }
                        .disabled(!address.contains("@") || app.signingIn != nil)
                }
            }
            if let e = app.signingIn {
                Section {
                    if let c = app.deviceCode {
                        LabeledContent("Enter this code at \(c.url)") {
                            Text(c.code).font(.title3.monospaced()).textSelection(.enabled)
                        }
                    }
                    LabeledContent(provider.usesAppPassword ? "Checking the password for \(e)" : "Waiting for you to sign in to \(e) in your browser") {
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
                    if service.config.plan == .local {
                        LabeledContent("Model on this Mac", value: LocalModel.choices[0].name)
                    }
                    if service.config.plan == .claude {
                        TextField("Emails per scan", value: $service.config.batchSize, format: .number)
                    }
                } header: {
                    Text(service.email)
                } footer: {
                    Text("The AI reads only emails that the built-in rules can't decide. On this Mac, nothing leaves the computer; a model is downloaded the first time you use it. With Claude, the subject, sender and start of those emails go to Anthropic. Expect roughly $5 to $8 for 2,000 emails.")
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

struct CleanupSettings: View {
    @Environment(AppModel.self) private var app
    @State private var pending: Pending?

    /// Turning it on moves the waiting emails, so it asks like any other delete.
    private func automatic(_ service: ReviewService) -> Binding<Bool> {
        .init(get: { service.deletesByItself }) { on in
            let n = service.dashboard.waiting
            guard on, n > 0, !service.undoWorks else { return service.deletesByItself = on }
            pending = Pending(n) { service.deletesByItself = true }
        }
    }

    var body: some View {
        Form {
            if let service = app.service {
                @Bindable var service = service
                Section {
                    Toggle("Delete mail from senders I decided on as it arrives", isOn: automatic(service))
                } header: {
                    Text(service.email)
                } footer: {
                    Text("Turning this on also moves the \(service.dashboard.waiting.formatted()) waiting now to Trash. The app checks for new mail every half hour while it's open.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Unsubscribe when I delete a sender's emails", isOn: $service.unsubscribesByItself)
                    Toggle("Send unsubscribe emails without asking", isOn: $service.sendsWithoutAsking)
                } footer: {
                    Text("Each delete starts 30 seconds after you decide, and unsubscribes follow it. Undo before then to stay subscribed. The app always asks before emailing an address that may belong to a person.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .confirming($pending)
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
