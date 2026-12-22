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
        }
        Settings { SettingsView().environment(app) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var app: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let jobs = app?.runningJobs, !jobs.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Inbox Reaper is still working"
        alert.informativeText =
            jobs.contains { $0.kind == .delete }
            ? "Emails are being moved to Trash. If you quit now, the page stays in review and you can finish it later."
            : "If you quit now, the scan stops. AI answers so far are saved, so running it again won't pay for them twice."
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
    }

    var runningJobs: [Job] {
        services.values.flatMap { [$0.job, $0.prefetchJob] }.compactMap { $0 }.filter(\.running)
    }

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
                guard let provider else { throw ReaperError("Choose Gmail or Outlook for \(email) in Settings") }
                return Mailbox(server: provider.server, user: email) { try await credentials.token(for: $0) }
            }
            services[email] = s
            service = s
        } catch { openError = error.localizedDescription }
    }

    func attempt(_ work: () throws -> Void) {
        do { try work() } catch { self.error = error.localizedDescription }
    }

    func signIn(_ address: String, provider: Provider) {
        let email = address.trimmingCharacters(in: .whitespaces).lowercased()
        guard email.contains("@"), !email.contains("/") else {
            error = "Enter a full email address"
            return
        }
        signInTask?.cancel()
        signingIn = email
        signInTask = Task {
            do {
                try await credentials.signIn(
                    email, provider: provider,
                    open: { url in Task { @MainActor in NSWorkspace.shared.open(url) } },
                    code: { c in Task { @MainActor in self.deviceCode = c } })
                let files = AccountFiles(home: AccountFiles.home, email: email)
                var config = files.loadConfig(email: email)
                config.provider = provider
                try files.save(config)
                if !accounts.contains(email) { accounts = (accounts + [email]).sorted() }
                services[email] = runningJobs.isEmpty ? nil : services[email]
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
    case clean = "Clean Up"
    case unsubscribe = "Unsubscribe"
    case train = "Train"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .clean: "tray.full"
        case .unsubscribe: "envelope.badge.shield.half.filled"
        case .train: "graduationcap"
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @State private var page: Page? = .clean

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in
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
        } detail: {
            if let service = app.service {
                Group {
                    switch page ?? .clean {
                    case .clean: CleanView(service: service, goTrain: { page = .train })
                    case .unsubscribe: UnsubscribeView(service: service)
                    case .train: TrainView(service: service)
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
                    Text("Add your Gmail or Outlook address to start.")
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
