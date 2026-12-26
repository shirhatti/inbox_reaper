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
        .task(id: service.actions.map(\.moved.count).reduce(0, +)) {
            senders = UnsubscribeSender.list(service.pages.flatMap { service.rows($0.id, "deleted.jsonl").filter(\.isDelete) })
        }
    }

    @ViewBuilder private func link(_ s: String, _ title: String) -> some View {
        if let url = URL(string: s) { Link(title, destination: url).help(s) }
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
