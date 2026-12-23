import AppKit
import FlickrKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showConnect = false
    @State private var cacheSize: String = "—"

    // Local open-weight model detection
    @State private var detectedLocalModels: [String] = []
    @State private var localServerStatus: String?
    @State private var isProbingLocalServer = false

    // Gemini model detection, quota test & Google Cloud OAuth
    @State private var detectedGeminiModels: [String] = []
    @State private var geminiStatus: String?
    @State private var geminiStatusIsError = false
    @State private var isProbingGemini = false
    @State private var isTestingGemini = false
    @State private var isSigningInGoogle = false
    @State private var googleAuthTask: Task<Void, Never>?
    @State private var savedBadge = false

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
        .frame(width: 560, height: 540)
        .sheet(isPresented: $showConnect) {
            ConnectView().environment(model)
        }
        .onDisappear {
            googleAuthTask?.cancel()
        }
    }

    private func flickrTab(model: AppModel) -> some View {
        @Bindable var model = model
        return Form {
            Section {
                TextField("API key", text: $model.app.key)
                SecureField("Shared secret", text: $model.app.secret)
                Button("Save") { model.saveCredentials() }
                    .disabled(!model.app.isFilled)
            } header: {
                Text("Application")
            } footer: {
                Link("Create a key at flickr.com/services/apps/create",
                     destination: URL(string: "https://www.flickr.com/services/apps/create/")!)
                    .font(.caption)
            }

            Section("Account") {
                if let token = model.token {
                    LabeledContent("Signed in as", value: token.username.isEmpty ? token.userID : token.username)
                    LabeledContent("Access level", value: model.permission.label)
                    HStack {
                        Button("Reconnect…") { showConnect = true }
                        Button("Sign Out", role: .destructive) { model.signOut() }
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
        }
        .formStyle(.grouped)
    }

    private func aiTab(model: AppModel) -> some View {
        @Bindable var model = model
        let appleStatus = AppleVisionAnalyzer.status()

        return Form {
            Section("Provider") {
                Picker("AI Vision engine", selection: $model.visionSettings.provider) {
                    ForEach(VisionProvider.allCases) { provider in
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
                    if savedBadge {
                        Label("Saved", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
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
                Text("Google AI Studio includes a rate-limited free tier as well as pay-as-you-go billing. Falls back to GEMINI_API_KEY when left blank.")
                    .font(.caption)
            } else {
                Text("Uses your own Google Cloud Desktop OAuth client with the official generative-language scope (bills your Google Cloud API quota, not consumer Google One subscriptions).")
                    .font(.caption)
            }
        }

        let hasGeminiCredentials = model.visionSettings.geminiAuthMode == .apiKey
            ? model.hasGeminiKey
            : model.googleOAuthToken != nil

        let isGemmaModel = model.visionSettings.geminiModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("gemma-")

        Section {
            TextField("Model ID", text: $model.visionSettings.geminiModel)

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
                    Task { await detectGeminiModels() }
                }
                .disabled(isProbingGemini || isTestingGemini || !hasGeminiCredentials)

                Button(isTestingGemini ? "Testing…" : "Test Model") {
                    Task { await testSelectedGeminiModel() }
                }
                .disabled(isTestingGemini || isProbingGemini || !model.canRunVision)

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
            Button("Save") { model.saveCredentials() }
        } header: {
            Text("Anthropic Credentials")
        } footer: {
            Text("Falls back to the ANTHROPIC_API_KEY environment variable when left blank.")
                .font(.caption)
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

        Section {
            HStack(spacing: 6) {
                Text("Runner").foregroundStyle(.secondary)
                Spacer()
                ForEach(LocalServerVision.runnerPresets) { runner in
                    let isSelected = LocalServerVision.normalizeBaseURL(model.visionSettings.localServerURL) == runner.baseURL
                    Button(runner.label) {
                        model.visionSettings.localServerURL = runner.baseURL
                        localServerStatus = runner.hint
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? .accentColor : .secondary)
                    .controlSize(.small)
                }
            }

            TextField("Base URL", text: $model.visionSettings.localServerURL)
            TextField("Model name", text: $model.visionSettings.localServerModel)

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
                    Task { await detectLocalModels(baseURL: model.visionSettings.localServerURL) }
                }
                .disabled(isProbingLocalServer)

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
            Text("Runs 100% locally on Apple Silicon at $0 cost. Recommended: Google's Gemma 3 (ollama pull gemma3:12b), Qwen 2.5 VL, or Llama 3.2 Vision via Ollama, LM Studio, or MLX-VLM.")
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
                geminiStatus = error.localizedDescription
            }
        }
    }

    private func saveCredentialsWithFeedback() {
        model.saveCredentials()
        savedBadge = true
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            savedBadge = false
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
            detectedGeminiModels = models
            geminiStatusIsError = false
            geminiStatus = models.isEmpty
                ? "Connected, but no generateContent models were returned."
                : "Found \(models.count) Gemini/Gemma model\(models.count == 1 ? "" : "s"). Use Test Model to verify quota for your selected model."
        } catch {
            detectedGeminiModels = []
            geminiStatusIsError = true
            geminiStatus = error.localizedDescription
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
            geminiStatusIsError = false
            geminiStatus = summary
        } catch {
            geminiStatusIsError = true
            geminiStatus = error.localizedDescription
        }
    }

    private func detectLocalModels(baseURL: String) async {
        isProbingLocalServer = true
        localServerStatus = nil
        defer { isProbingLocalServer = false }
        do {
            let models = try await LocalServerVision.listModels(baseURL: baseURL)
            detectedLocalModels = models
            localServerStatus = models.isEmpty
                ? "Connected, but no models are currently installed. Try `ollama pull gemma3:12b`."
                : "Found \(models.count) local model\(models.count == 1 ? "" : "s")."
        } catch {
            detectedLocalModels = []
            localServerStatus = error.localizedDescription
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
                    .disabled(!model.isConnected || model.isSyncingIndex)

                    Button("Rebuild Full Index") {
                        model.rebuildIndex()
                    }
                    .disabled(!model.isConnected || model.isSyncingIndex)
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
                Button("Clear EXIF Cache") {
                    Task {
                        await model.exifCache.clear()
                        model.report("EXIF cache cleared.", kind: .success)
                    }
                }
            }
            Section {
                Text("Credentials live in your login keychain. The local search index, thumbnails, and EXIF cache live under ~/Library/Application Support and ~/Library/Caches.")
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
