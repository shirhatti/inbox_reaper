import AppKit
import ReaperCore
import ReaperMLX
import SwiftUI

@main
struct InboxReaperApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var app = AppModel()

    var body: some Scene {
        Window("Inbox Reaper", id: "main") {
            RootView()
                .environment(app)
                .frame(minWidth: 860, minHeight: 560)
                .onAppear { delegate.app = app }
        }
        .defaultSize(width: 1180, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Go") {
                ForEach(Array(Page.allCases.enumerated()), id: \.element) { i, p in
                    Button(p.rawValue) { app.show(p) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
                }
            }
            CommandMenu("Training") {
                Button("Save 300 Recent Emails to Label") { app.attempt { try app.service?.sample(300) } }
                    .disabled(app.service?.isBusy != false)
            }
        }
        Settings { SettingsView().environment(app) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var app: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A scan carries on where it left off next time; only moves are worth a question
        guard let app, app.isMoving else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Inbox Reaper is still working"
        alert.informativeText =
            "Emails are still on their way to Trash. If you quit now, the rest wait in the app until you continue."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var accounts: [String]
    private(set) var service: ReviewService?
    private(set) var openError: String?
    var modelDownload: Double?
    private(set) var page = Page.home
    /// What the Senders page was asked to show.
    private(set) var focus = SendersView.Focus()
    var error: String?
    /// The Outlook code to type in the browser while a sign-in waits.
    var deviceCode: DeviceCode?
    private(set) var signingIn: String?

    @ObservationIgnored let credentials = Accounts()
    @ObservationIgnored private var services: [String: ReviewService] = [:]
    @ObservationIgnored private var local: LocalModel!
    @ObservationIgnored private var signInTask: Task<Void, Never>?

    var selected: String? { didSet { if selected != oldValue { open() } } }

    init() {
        accounts = AccountFiles.accounts()
        local = LocalModel { [weak self] fraction in
            Task { @MainActor in self?.modelDownload = fraction }
        }
        let last = UserDefaults.standard.string(forKey: "account")
        selected = accounts.contains(last ?? "") ? last : accounts.first
        open()
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(1800))
                guard let self else { return }
                self.checkForNewMail()
            }
        }
    }

    /// Accounts with something going on, for the sidebar.
    var working: [ReviewService] {
        services.values.filter { $0.isBusy || $0.moving != nil || $0.isCooling }.sorted { $0.email < $1.email }
    }
    var isMoving: Bool { services.values.contains { $0.moving != nil || $0.isCooling } }
    var isWorking: Bool { isMoving || services.values.contains(where: \.isBusy) }

    private func open() {
        openError = nil
        service = nil
        guard let email = selected else { return }
        UserDefaults.standard.set(email, forKey: "account")
        if let s = services[email] {
            service = s
            return
        }
        do {
            let provider = Provider(email: email) ?? AccountFiles(home: AccountFiles.home, email: email)
                .loadConfig(email: email).provider
            let credentials = credentials
            let s = try ReviewService(email: email, local: local) {
                guard let provider else { throw ReaperError("Sign in to \(email) in Settings") }
                return Mailbox(server: provider.server, user: email) { try await credentials.token(for: $0) }
            }
            services[email] = s
            service = s
            // One scan at a time: they'd share the on-device model
            if !services.values.contains(where: \.isBusy) { s.resumeScanning() }
        } catch { openError = error.localizedDescription }
    }

    /// Scans what arrived since, unless something is running or you paused.
    private func checkForNewMail() {
        guard !isWorking, let service else { return }
        service.resumeScanning()
    }

    func show(_ p: Page, _ f: SendersView.Focus = .init()) {
        focus = f
        page = p
    }

    func attempt(_ work: () throws -> Void) {
        do { try work() } catch { self.error = error.localizedDescription }
    }

    func signIn(_ address: String, provider: Provider, appPassword: String? = nil) {
        let email = address.trimmingCharacters(in: .whitespaces).lowercased()
        guard email.contains("@"), !email.contains("/") else {
            error = "Enter a full email address"
            return
        }
        signInTask?.cancel()
        signingIn = email
        signInTask = Task {
            do {
                if let appPassword {
                    try await credentials.signIn(email, provider: provider, appPassword: appPassword)
                } else {
                    try await credentials.signIn(
                        email, provider: provider,
                        open: { url in Task { @MainActor in NSWorkspace.shared.open(url) } },
                        code: { c in Task { @MainActor in self.deviceCode = c } })
                }
                let files = AccountFiles(home: AccountFiles.home, email: email)
                var config = files.loadConfig(email: email)
                config.provider = provider
                try files.save(config)
                if !accounts.contains(email) { accounts = (accounts + [email]).sorted() }
                services[email] = isWorking ? services[email] : nil
                selected = email
                open()
                NSApp.activate()
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            deviceCode = nil
            signingIn = nil
        }
    }

    func cancelSignIn() { signInTask?.cancel() }
}

enum Page: String, CaseIterable, Identifiable {
    case home = "Home"
    case senders = "Senders"
    case decided = "Decided"
    case unsubscribe = "Unsubscribe"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: "chart.xyaxis.line"
        case .senders: "person.2"
        case .decided: "clock.arrow.circlepath"
        case .unsubscribe: "envelope.badge.shield.half.filled"
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(Page.allCases, selection: .init(get: { app.page }, set: { if let p = $0 { app.show(p) } })) { p in
                Label(p.rawValue, systemImage: p.icon).tag(p)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .safeAreaInset(edge: .top) {
                if app.accounts.count > 1 {
                    Picker("Account", selection: $app.selected) {
                        ForEach(app.accounts, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .padding(.horizontal, 10)
                }
            }
            .safeAreaInset(edge: .bottom) {
                // On every page, so it's never a guess whether anything is happening
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(app.working, id: \.email) { WorkStatus(service: $0, named: app.accounts.count > 1) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } detail: {
            if let service = app.service {
                Group {
                    switch app.page {
                    case .home: HomeView(service: service)
                    case .senders: SendersView(service: service, focus: app.focus).id(app.focus)
                    case .decided: DecidedView(service: service)
                    case .unsubscribe: UnsubscribeView(service: service)
                    }
                }
                .navigationSubtitle(service.email)
                .id(service.email)
            } else if let e = app.openError {
                ContentUnavailableView("Can't open this account", systemImage: "exclamationmark.triangle", description: Text(e))
            } else {
                ContentUnavailableView {
                    Label("No account yet", systemImage: "envelope")
                } description: {
                    Text("Add your Gmail, Outlook or AOL address to start.")
                } actions: {
                    SettingsLink { Text("Add Account…") }
                }
            }
        }
        .alert("Something went wrong", isPresented: .init(get: { app.error != nil }, set: { if !$0 { app.error = nil } })) {
            Button("OK") {}
        } message: {
            Text(app.error ?? "")
        }
    }
}
