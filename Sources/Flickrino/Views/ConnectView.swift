import FlickrKit
import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var permission: FlickrPermission = .write
    @State private var useLoopback = true
    @State private var pending: AuthService.Pending?
    @State private var verifier = ""
    @State private var status = ""
    @State private var isWorking = false
    @State private var failure: String?
    @State private var authTask: Task<Void, Never>?
    /// A sign-in to a different account, held until the user agrees to replace the current one.
    @State private var accountSwitch: (token: FlickrAccessToken, permission: FlickrPermission)?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to Flickr").font(.title2.bold())
            Text("Flickr opens in your browser. Approve \(AppInfo.name) there, and you'll come straight back.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Picker("Access level", selection: $permission) {
                    ForEach(FlickrPermission.allCases, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }
                .disabled(pending != nil)

                if permission == .delete {
                    Label(
                        "Delete scope allows permanent removal of photos from Flickr. Choose Read and write unless you need in-app deletion.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }

                // The built-in key is registered to return by itself.
                if model.app != .builtIn {
                    Toggle("Return automatically via a local callback", isOn: $useLoopback)
                        .disabled(pending != nil)
                    Text(useLoopback
                         ? "\(AppInfo.name) listens on 127.0.0.1 for the redirect. Turn this off if your API key is registered as a desktop app, which makes Flickr show a nine-digit code instead."
                         : "Flickr will show a nine-digit code. Paste it below once you have it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            if pending != nil, !useLoopback {
                HStack {
                    TextField("Nine-digit code", text: $verifier)
                        .textFieldStyle(.roundedBorder)
                    Button("Finish") {
                        authTask?.cancel()
                        authTask = Task { await finishWithCode() }
                    }
                    .disabled(verifier.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                }
            }

            if !status.isEmpty {
                HStack(spacing: 8) {
                    if isWorking { ProgressView().controlSize(.small) }
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let pending {
                    Button("Reopen Flickr") { NSWorkspace.shared.open(pending.authorizeURL) }
                }
                Spacer()
                Button("Cancel") {
                    cancelAndStop()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(pending == nil ? "Open Flickr" : "Start Over") {
                    authTask?.cancel()
                    authTask = Task { await begin() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
            }
        }
        .padding(22)
        .frame(width: 500)
        .onDisappear { cancelAndStop() }
        .confirmationDialog(
            "Switch to \(accountSwitch.map { Self.name(of: $0.token) } ?? "another account")?",
            isPresented: Binding(get: { accountSwitch != nil }, set: { if !$0 { accountSwitch = nil } }),
            titleVisibility: .visible,
            // Handed to the button because `accountSwitch` is cleared as the dialog closes.
            presenting: accountSwitch
        ) { next in
            Button("Switch Account", role: .destructive) {
                adopt(next.token, permission: next.permission)
            }
            Button("Cancel", role: .cancel) { status = "" }
        } message: { _ in
            Text((model.unfinishedWork.map { "\($0) Switching ends that.\n\n" } ?? "") + "You\u{2019}re connected as \(model.token.map(Self.name(of:)) ?? "another account"). Switching removes that account\u{2019}s local index, AI analyses, and EXIF data from this Mac. Nothing on Flickr changes.")
        }
    }

    private func cancelAndStop() {
        authTask?.cancel()
        authTask = nil
        pending?.server?.stop()
        pending = nil
    }

    private static func name(of token: FlickrAccessToken) -> String {
        token.username.isEmpty ? token.userID : token.username
    }

    private func adoptAndRefresh(token: FlickrAccessToken) async throws {
        status = "Verifying granted permissions…"
        let verifyClient = FlickrClient(app: model.app, token: token, permission: permission)
        let effectivePermission = (try? await verifyClient.checkTokenPermission()) ?? permission
        // Canceling while the permissions were being checked must not connect after all.
        try Task.checkCancellation()
        pending?.server?.stop()
        pending = nil
        if let current = model.token, current.userID != token.userID {
            accountSwitch = (token, effectivePermission)
        } else {
            adopt(token, permission: effectivePermission)
        }
    }

    private func adopt(_ token: FlickrAccessToken, permission: FlickrPermission) {
        model.adopt(token: token, permission: permission)
        let appModel = model
        // Detach library refresh from sheet lifecycle so dismissing ConnectView does not cancel it.
        Task { @MainActor in
            await appModel.refreshAll()
        }
        dismiss()
    }

    private func begin() async {
        pending?.server?.stop()
        pending = nil
        verifier = ""
        failure = nil
        isWorking = true
        status = "Asking Flickr for a request token…"
        defer { isWorking = false }

        do {
            let started = try await AuthService.begin(
                app: model.app, permission: permission, useLoopback: useLoopback
            )
            pending = started
            NSWorkspace.shared.open(started.authorizeURL)

            if useLoopback {
                status = "Waiting for you to approve in the browser…"
                let token = try await AuthService.completeViaLoopback(app: model.app, pending: started)
                try await adoptAndRefresh(token: token)
            } else {
                status = "Approve in the browser, then paste the code Flickr shows you."
            }
        } catch is CancellationError {
            status = ""
            pending?.server?.stop()
            pending = nil
        } catch {
            failure = HardenedSession.redactSensitiveText(error.localizedDescription)
            status = ""
            pending?.server?.stop()
            pending = nil
        }
    }

    private func finishWithCode() async {
        guard let pending else { return }
        isWorking = true
        failure = nil
        status = "Exchanging the code for an access token…"
        defer { isWorking = false }

        do {
            let token = try await AuthService.complete(app: model.app, pending: pending, verifier: verifier)
            try await adoptAndRefresh(token: token)
        } catch is CancellationError {
            status = ""
        } catch {
            failure = HardenedSession.redactSensitiveText(error.localizedDescription)
            status = ""
        }
    }
}
