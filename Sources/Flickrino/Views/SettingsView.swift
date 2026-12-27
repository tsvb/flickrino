import AppKit
import FlickrKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showConnect = false
    @State private var confirmSignOut = false
    @State private var revealFlickrAPIKey = false
    @State private var cacheSize: String = "—"
    @State private var confirmClearEXIF = false
    /// The API key as typed. The app keeps using the saved one until Save.
    @State private var editedApp = FlickrAppCredentials(key: "", secret: "")
    /// Whether to use a key the person entered instead of the one built into the app.
    @State private var usesOwnKey = false

    // Local open-weight model detection
    @State private var detectedLocalModels: [String] = []
    @State private var localServerStatus: String?
    @State private var isProbingLocalServer = false
    @State private var detectLocalTask: Task<Void, Never>?

    // Gemini model detection, quota test & Google Cloud OAuth
    @State private var detectedGeminiModels: [String] = []
    @State private var geminiStatus: String?
    @State private var geminiStatusIsError = false
    @State private var isProbingGemini = false
    @State private var isTestingGemini = false
    @State private var isSigningInGoogle = false
    @State private var googleAuthTask: Task<Void, Never>?
    @State private var detectGeminiTask: Task<Void, Never>?
    @State private var testGeminiTask: Task<Void, Never>?
    @State private var savedBadgeTask: Task<Void, Never>?
    @State private var savedBadge = false
    @State private var saveError: String?

    var body: some View {
        @Bindable var model = model

        TabView {
            flickrTab(model: model)
                .tabItem { Label("Flickr", systemImage: "camera") }
            aiTab(model: model)
                .tabItem { Label("AI", systemImage: "sparkles") }
            storageTab
                .tabItem { Label("Storage", systemImage: "internaldrive") }
        }
        .frame(width: 560, height: 560)
        .sheet(isPresented: $showConnect) {
            ConnectView().environment(model)
        }
        .task {
            model.refreshAppleVisionStatus()
        }
        .onDisappear {
            googleAuthTask?.cancel()
            detectGeminiTask?.cancel()
            testGeminiTask?.cancel()
            detectLocalTask?.cancel()
            savedBadgeTask?.cancel()
            model.flushVisionSettingsPersistence()
        }
    }

    private var showsKeyFields: Bool { usesOwnKey || !FlickrAppCredentials.builtIn.isFilled }

    private func flickrTab(model: AppModel) -> some View {
        Form {
            if let errStatus = model.credentialLoadError {
                Section {
                    Label(
                        "Keychain read failed (status \(errStatus)). Saving is disabled until Keychain access is restored so existing credentials cannot be overwritten.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("Retry Keychain Read") {
                        Task {
                            await model.loadCredentials()
                            if model.isConnected { await model.refreshAll() }
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section {
                if FlickrAppCredentials.builtIn.isFilled {
                    Toggle("Use my own Flickr API key", isOn: $usesOwnKey)
                        .onChange(of: usesOwnKey) { _, own in
                            if !own {
                                editedApp = .builtIn
                            } else if editedApp == .builtIn {
                                editedApp = FlickrAppCredentials(key: "", secret: "")
                            }
                        }
                }
                if showsKeyFields {
                    HStack(spacing: 6) {
                        if revealFlickrAPIKey {
                            TextField("API key", text: $editedApp.key)
                        } else {
                            SecureField("API key", text: $editedApp.key)
                        }
                        Button {
                            revealFlickrAPIKey.toggle()
                        } label: {
                            Image(systemName: revealFlickrAPIKey ? "eye.slash" : "eye").accessibilityLabel(revealFlickrAPIKey ? "Hide API key" : "Reveal API key")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(revealFlickrAPIKey ? "Hide API key" : "Reveal API key")
                    }
                    SecureField("Shared secret", text: $editedApp.secret)
                }
                if model.isConnected, editedApp != model.app {
                    Text("Your sign-in belongs to the current key. After saving a different one, choose Reconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if showsKeyFields || editedApp != model.app {
                    HStack {
                        Button("Save") {
                            model.app = editedApp
                            saveCredentialsWithFeedback()
                        }
                        .disabled(!editedApp.isFilled || model.credentialLoadError != nil)
                        saveOutcome
                    }
                }
            } header: {
                Text("Application")
            } footer: {
                if showsKeyFields {
                    Link("Create a key at flickr.com/services/apps/create",
                         destination: URL(string: "https://www.flickr.com/services/apps/create/")!)
                        .font(.caption)
                }
            }

            Section("Account") {
                if let token = model.token {
                    LabeledContent("Signed in as", value: token.username.isEmpty ? token.userID : token.username)
                    LabeledContent("Access level", value: model.permission.label)
                    HStack {
                        Button("Reconnect…") { showConnect = true }
                        Button("Sign Out\u{2026}", role: .destructive) { confirmSignOut = true }
                    }
                    .confirmationDialog(
                        "Sign out of Flickr?",
                        isPresented: $confirmSignOut,
                        titleVisibility: .visible
                    ) {
                        Button("Sign Out", role: .destructive) { model.signOut() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text((model.unfinishedWork.map { "\($0) Signing out ends that.\n\n" } ?? "")
                            + "This removes the local index, AI analyses, EXIF data, and saved Smart Views from this Mac. Nothing on Flickr changes. To withdraw this app\u{2019}s access as well, remove it in your account settings on flickr.com.")
                    }
                    if !model.canDelete {
                        Text("Reconnect and choose \u{201C}Read, write, and delete\u{201D} to enable photo deletion.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Not connected.").foregroundStyle(.secondary)
                    Button("Connect to Flickr") { showConnect = true }
                        .disabled(!model.app.isFilled)
                }
            }

            Section { FlickrNotice() }
        }
        .formStyle(.grouped)
        .onChange(of: model.app, initial: true) { _, saved in
            editedApp = saved
            usesOwnKey = saved.isFilled && saved != .builtIn
        }
    }

    private func aiTab(model: AppModel) -> some View {
        @Bindable var model = model
        let appleStatus = model.cachedAppleVisionStatus

        return Form {
            Section("Provider") {
                Picker("AI Vision engine", selection: $model.visionSettings.provider) {
                    ForEach(model.visionProviderChoices) { provider in
                        Text(provider.label).tag(provider)
                    }
                }

                switch model.visionSettings.provider {
                case .appleOnDevice:
                    HStack(spacing: 8) {
                        Image(systemName: appleStatus.onDeviceAvailable ? "checkmark.circle.fill" : "info.circle.fill")
                            .foregroundStyle(appleStatus.onDeviceAvailable ? .green : .orange)
                        Text(appleStatus.onDeviceSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .applePrivateCloud:
                    HStack(spacing: 8) {
                        Image(systemName: appleStatus.privateCloudAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(appleStatus.privateCloudAvailable ? .green : .orange)
                        Text(appleStatus.privateCloudSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .gemini, .claude, .localServer:
                    EmptyView()
                }

                if let recipient = model.visionSettings.photoRecipient {
                    photoConsentRow(recipient, model: model)
                }
            }

            switch model.visionSettings.provider {
            case .gemini:
                geminiSections(model: model)
            case .claude:
                claudeSections(model: model)
            case .localServer:
                localOpenWeightSections(model: model)
            case .appleOnDevice, .applePrivateCloud:
                EmptyView()
            }

            Section("What to ask for") {
                Toggle("Description", isOn: $model.visionSettings.describe)
                Toggle("Suggested title", isOn: $model.visionSettings.suggestTitle)
                Toggle("Suggested tags", isOn: $model.visionSettings.suggestTags)
                Toggle("Technical quality read", isOn: $model.visionSettings.assessQuality)
                TextField("Extra instructions", text: $model.visionSettings.extraInstructions, axis: .vertical)
                    .lineLimit(2...4)
            }
        }
        .formStyle(.grouped)
    }

    /// Whether this service may get photos, with a way to withdraw that. Agreeing happens where photos
    /// are about to be sent.
    private func photoConsentRow(_ recipient: VisionProvider, model: AppModel) -> some View {
        let company = model.visionSettings.destinationLabel
        return LabeledContent {
            if model.visionSettings.needsPhotoConsent {
                Text("Asks before the first one").foregroundStyle(.secondary)
            } else {
                Button("Withdraw Permission") { model.withdrawPhotoConsent(from: recipient) }
            }
        } label: {
            Text("Sending photos to \(company)")
            if let policy = Self.privacyPolicy(of: recipient) {
                Link("\(company)\u{2019}s privacy policy", destination: policy).font(.caption)
            }
        }
    }

    private static func privacyPolicy(of recipient: VisionProvider) -> URL? {
        switch recipient {
        case .applePrivateCloud: URL(string: "https://www.apple.com/legal/privacy/")
        case .gemini: URL(string: "https://policies.google.com/privacy")
        case .claude: URL(string: "https://www.anthropic.com/legal/privacy")
        case .appleOnDevice, .localServer: nil
        }
    }

    // MARK: - Google Gemini Settings

    @ViewBuilder
    private func geminiSections(model: AppModel) -> some View {
        @Bindable var model = model

        Section {
            Picker("Authentication", selection: $model.visionSettings.geminiAuthMode) {
                ForEach(GeminiAuthMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            if model.visionSettings.geminiAuthMode == .apiKey {
                SecureField("Gemini API key", text: $model.geminiKey)
                HStack {
                    Button("Save") { saveCredentialsWithFeedback() }
                        .disabled(model.credentialLoadError != nil)
                    saveOutcome
                    Spacer()
                    Link("Get a key / check quota in AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
                        .font(.caption)
                }
            } else {
                TextField("Google OAuth Client ID", text: $model.googleOAuthClientID)
                SecureField("Client Secret (if required by client)", text: $model.googleOAuthClientSecret)

                if let token = model.googleOAuthToken {
                    LabeledContent("Signed in", value: token.email.isEmpty ? "Connected" : token.email)
                }

                HStack {
                    Button("Save Client") { model.saveCredentials() }
                        .disabled(model.credentialLoadError != nil)
                    if isSigningInGoogle {
                        Button("Cancel Sign-In") {
                            googleAuthTask?.cancel()
                            isSigningInGoogle = false
                        }
                        ProgressView().controlSize(.small)
                    } else {
                        Button(model.googleOAuthToken == nil ? "Sign in with Google…" : "Reconnect…") {
                            startGoogleSignIn()
                        }
                        .disabled(model.googleOAuthClientID.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if model.googleOAuthToken != nil {
                        Button("Sign Out", role: .destructive) { model.signOutGoogle() }
                    }
                }
            }
        } header: {
            Text("Google Gemini Credentials")
        } footer: {
            if model.visionSettings.geminiAuthMode == .apiKey {
                Text("Google AI Studio includes a rate-limited free tier as well as pay-as-you-go billing." + (BackupDestination.isSandboxed ? "" : " Falls back to GEMINI_API_KEY when left blank."))
                    .font(.caption)
            } else {
                Text("Uses your own Google Cloud Desktop OAuth client with the official generative-language scope (bills your Google Cloud API quota, not consumer Google One subscriptions).")
                    .font(.caption)
            }
        }

        let hasGeminiCredentials = model.visionSettings.geminiAuthMode == .apiKey
            ? model.hasGeminiKey
            : model.googleOAuthToken != nil

        let validatedModelName = URLValidator.validatedGeminiModelName(model.visionSettings.geminiModel)
        let isGeminiModelValid = validatedModelName != nil
        let isGemmaModel = (validatedModelName ?? model.visionSettings.geminiModel)
            .lowercased()
            .hasPrefix("gemma-")

        Section {
            TextField("Model ID", text: $model.visionSettings.geminiModel)

            if !model.visionSettings.geminiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isGeminiModelValid {
                Label("Invalid model ID. Use only letters, numbers, '.', '_', and '-' (no slashes, '..', or query characters).", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("Thinking", selection: $model.visionSettings.geminiThinkingLevel) {
                ForEach(GeminiThinkingLevel.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            .disabled(isGemmaModel)

            HStack {
                Menu("Presets") {
                    ForEach(GeminiVision.presetModels, id: \.id) { preset in
                        Button(preset.label) {
                            model.visionSettings.geminiModel = preset.id
                        }
                    }
                }
                .fixedSize()

                Button(isProbingGemini ? "Detecting…" : "Detect Models") {
                    detectGeminiTask?.cancel()
                    detectGeminiTask = Task { await detectGeminiModels() }
                }
                .disabled(isProbingGemini || isTestingGemini || !hasGeminiCredentials)

                Button(isTestingGemini ? "Testing…" : "Test Model") {
                    testGeminiTask?.cancel()
                    testGeminiTask = Task { await testSelectedGeminiModel() }
                }
                .disabled(isTestingGemini || isProbingGemini || !isGeminiModelValid || !hasGeminiCredentials)

                if !detectedGeminiModels.isEmpty {
                    Menu("Detected (\(detectedGeminiModels.count))") {
                        ForEach(detectedGeminiModels, id: \.self) { name in
                            Button(name) { model.visionSettings.geminiModel = name }
                        }
                    }
                    .fixedSize()
                }
            }

            if let geminiStatus {
                Text(geminiStatus)
                    .font(.caption)
                    .foregroundStyle(geminiStatusIsError ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Gemini Model")
        } footer: {
            Text("Low or Minimal thinking makes models like gemini-helium much faster and cheaper for photo descriptions and tags.")
                .font(.caption)
        }
    }

    // MARK: - Claude Settings

    @ViewBuilder
    private func claudeSections(model: AppModel) -> some View {
        @Bindable var model = model

        Section {
            SecureField("Anthropic API key", text: $model.anthropicKey)
            HStack {
                Button("Save") { saveCredentialsWithFeedback() }
                    .disabled(model.credentialLoadError != nil)
                saveOutcome
            }
        } header: {
            Text("Anthropic Credentials")
        } footer: {
            // Apps from the App Store don't get a shell's environment.
            if !BackupDestination.isSandboxed {
                Text("Falls back to the ANTHROPIC_API_KEY environment variable when left blank.")
                    .font(.caption)
            }
        }

        Section("Claude Model") {
            Picker("Model", selection: $model.visionSettings.model) {
                ForEach(VisionSettings.availableModels, id: \.0) { id, label in
                    Text(label).tag(id)
                }
            }
            Picker("Effort", selection: $model.visionSettings.effort) {
                ForEach(VisionSettings.availableEfforts, id: \.self) { level in
                    Text(level.capitalized).tag(level)
                }
            }
            .disabled(model.visionSettings.model.hasPrefix("claude-haiku"))
        }
    }

    // MARK: - Open-Weight Local Models (Gemma 3, Qwen, Llama, etc.)

    @ViewBuilder
    private func localOpenWeightSections(model: AppModel) -> some View {
        @Bindable var model = model

        let urlCheckWithRemote = URLValidator.validateLocalServerURL(
            model.visionSettings.localServerURL,
            allowRemoteHTTPS: true
        )
        let effectiveURLCheck = URLValidator.validateLocalServerURL(
            model.visionSettings.localServerURL,
            allowRemoteHTTPS: model.visionSettings.allowRemoteLocalServerHTTPS
        )
        let isRemoteHTTPS: Bool = {
            if case .validRemoteHTTPS = urlCheckWithRemote { return true }
            return false
        }()
        let normalizedCurrent = LocalServerVision.normalizeBaseURL(
            model.visionSettings.localServerURL,
            allowRemoteHTTPS: model.visionSettings.allowRemoteLocalServerHTTPS
        )

        Section {
            HStack(spacing: 6) {
                Text("Runner").foregroundStyle(.secondary)
                Spacer()
                ForEach(LocalServerVision.runnerPresets) { runner in
                    let isSelected = normalizedCurrent == runner.baseURL
                    Button(runner.label) {
                        model.visionSettings.localServerURL = runner.baseURL
                        model.visionSettings.allowRemoteLocalServerHTTPS = false
                        localServerStatus = runner.hint
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? .accentColor : .secondary)
                    .controlSize(.small)
                }
            }

            TextField("Base URL", text: $model.visionSettings.localServerURL)
            TextField("Model name", text: $model.visionSettings.localServerModel)

            if isRemoteHTTPS {
                Toggle(isOn: $model.visionSettings.allowRemoteLocalServerHTTPS) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow sending photos to this remote HTTPS server")
                        Text("This URL is not localhost. Each photo you analyze is sent there over HTTPS, with its title, description, tags, and date taken.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            if case let .invalid(reason) = effectiveURLCheck {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Menu("Open-Weight Presets") {
                    ForEach(LocalServerVision.openWeightPresets) { preset in
                        Button(preset.label) {
                            model.visionSettings.localServerModel = preset.id
                            localServerStatus = "Ollama command: \(preset.ollamaPullCommand)"
                        }
                    }
                }
                .fixedSize()

                Button(isProbingLocalServer ? "Detecting…" : "Detect Running") {
                    let url = model.visionSettings.localServerURL
                    let allowRemote = model.visionSettings.allowRemoteLocalServerHTTPS
                    detectLocalTask?.cancel()
                    detectLocalTask = Task { await detectLocalModels(baseURL: url, allowRemoteHTTPS: allowRemote) }
                }
                .disabled(isProbingLocalServer || effectiveURLCheck.url == nil)

                if !detectedLocalModels.isEmpty {
                    Menu("Detected (\(detectedLocalModels.count))") {
                        ForEach(detectedLocalModels, id: \.self) { name in
                            Button(name) { model.visionSettings.localServerModel = name }
                        }
                    }
                    .fixedSize()
                }
            }

            if let localServerStatus {
                Text(localServerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("Open-Weight Local Server (Gemma 3 & Others)")
        } footer: {
            Text("Defaults to 100% local loopback inference (127.0.0.1 / localhost) at $0 cost. Non-loopback endpoints require HTTPS and explicit opt-in above.")
                .font(.caption)
        }
    }

    // MARK: - Actions

    private func startGoogleSignIn() {
        googleAuthTask?.cancel()
        isSigningInGoogle = true
        geminiStatusIsError = false
        geminiStatus = "Waiting for Google sign-in in browser…"
        let clientID = model.googleOAuthClientID
        let clientSecret = model.googleOAuthClientSecret

        googleAuthTask = Task {
            defer { isSigningInGoogle = false }
            do {
                let pending = try await GoogleOAuthService.begin(clientID: clientID)
                NSWorkspace.shared.open(pending.authorizeURL)
                let token = try await GoogleOAuthService.completeViaLoopback(
                    clientID: clientID,
                    clientSecret: clientSecret,
                    pending: pending
                )
                model.adoptGoogleOAuthToken(token)
                geminiStatusIsError = false
                geminiStatus = "Connected via Google Cloud OAuth."
            } catch is CancellationError {
                geminiStatus = nil
                geminiStatusIsError = false
            } catch {
                geminiStatusIsError = true
                geminiStatus = HardenedSession.redactSensitiveText(error.localizedDescription)
            }
        }
    }

    @ViewBuilder
    private var saveOutcome: some View {
        if savedBadge {
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        } else if let saveError {
            Label(saveError, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func saveCredentialsWithFeedback() {
        model.flushVisionSettingsPersistence()
        savedBadgeTask?.cancel()
        savedBadge = false
        saveError = nil
        model.saveCredentials { failure in
            saveError = failure
            guard failure == nil else { return }
            savedBadge = true
            savedBadgeTask = Task {
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled else { return }
                savedBadge = false
            }
        }
    }

    private func detectGeminiModels() async {
        isProbingGemini = true
        geminiStatus = nil
        geminiStatusIsError = false
        defer { isProbingGemini = false }
        do {
            let cred = try await model.resolveGeminiCredential()
            let models = try await GeminiVision.listModels(credential: cred)
            guard !Task.isCancelled else { return }
            detectedGeminiModels = models
            geminiStatusIsError = false
            geminiStatus = models.isEmpty
                ? "Connected, but no generateContent models were returned."
                : "Found \(models.count) Gemini/Gemma model\(models.count == 1 ? "" : "s"). Use Test Model to verify quota for your selected model."
        } catch is CancellationError {
            return
        } catch {
            detectedGeminiModels = []
            geminiStatusIsError = true
            geminiStatus = HardenedSession.redactSensitiveText(error.localizedDescription)
        }
    }

    private func testSelectedGeminiModel() async {
        isTestingGemini = true
        geminiStatus = nil
        geminiStatusIsError = false
        defer { isTestingGemini = false }
        do {
            let cred = try await model.resolveGeminiCredential()
            let summary = try await GeminiVision.testModel(
                credential: cred,
                model: model.visionSettings.geminiModel
            )
            guard !Task.isCancelled else { return }
            geminiStatusIsError = false
            geminiStatus = summary
        } catch is CancellationError {
            return
        } catch {
            geminiStatusIsError = true
            geminiStatus = HardenedSession.redactSensitiveText(error.localizedDescription)
        }
    }

    private func detectLocalModels(baseURL: String, allowRemoteHTTPS: Bool) async {
        isProbingLocalServer = true
        localServerStatus = nil
        defer { isProbingLocalServer = false }
        do {
            let models = try await LocalServerVision.listModels(
                baseURL: baseURL,
                allowRemoteHTTPS: allowRemoteHTTPS
            )
            guard !Task.isCancelled else { return }
            detectedLocalModels = models
            localServerStatus = models.isEmpty
                ? "Connected, but no models are currently installed. Try `ollama pull gemma3:12b`."
                : "Found \(models.count) local model\(models.count == 1 ? "" : "s")."
        } catch is CancellationError {
            return
        } catch {
            detectedLocalModels = []
            localServerStatus = HardenedSession.redactSensitiveText(error.localizedDescription)
        }
    }

    private var storageTab: some View {
        Form {
            Section("Local Search Index (SQLite FTS5)") {
                LabeledContent("Indexed photos", value: model.indexStats.photoCount.formatted())
                LabeledContent("Indexed albums", value: model.indexStats.albumCount.formatted())
                LabeledContent("With EXIF / AI Vision", value: "\(model.indexStats.exifIndexedCount.formatted()) / \(model.indexStats.visionIndexedCount.formatted())")
                LabeledContent(
                    "Index size",
                    value: ByteCountFormatter.string(fromByteCount: model.indexStats.databaseBytes, countStyle: .file)
                )
                if let lastSync = model.indexStats.lastIncrementalSync ?? model.indexStats.lastFullSync {
                    LabeledContent("Last synced", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                }
                HStack {
                    Button("Sync Updates") {
                        model.startIndexSync(forceFull: false)
                    }
                    .disabled(!model.isConnected || model.syncStatus.isSyncingIndex)

                    Button("Rebuild Full Index") {
                        model.rebuildIndex()
                    }
                    .disabled(!model.isConnected || model.syncStatus.isSyncingIndex)
                }
            }

            Section("Caches") {
                LabeledContent("Thumbnail cache", value: cacheSize)
                Button("Clear Thumbnail Cache") {
                    Task {
                        await ImageStore.shared.clearDisk()
                        await refreshCacheSize()
                    }
                }
                Button("Clear EXIF Cache…") { confirmClearEXIF = true }
                    .confirmationDialog(
                        "Clear the EXIF cache?",
                        isPresented: $confirmClearEXIF,
                        titleVisibility: .visible
                    ) {
                        Button("Clear EXIF Cache", role: .destructive) {
                            Task {
                                await model.exifCache.clear()
                                model.report("EXIF cache cleared.", kind: .success)
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Searching by camera or lens won\u{2019}t find photos until their EXIF is read from Flickr again.")
                    }
            }
            Section {
                Text("Credentials are kept in your login keychain. The local search index, EXIF table, and thumbnail cache stay on this Mac, readable only by your user account.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            await refreshCacheSize()
            await model.refreshIndexStats()
        }
    }

    private func refreshCacheSize() async {
        let bytes = await ImageStore.shared.diskUsageBytes()
        cacheSize = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
