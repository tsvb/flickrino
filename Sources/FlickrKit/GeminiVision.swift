import CryptoKit
import Foundation
import Synchronization

/// Authentication credential for the Google Gemini Developer API.
public enum GeminiCredential: Sendable {
    /// API key from Google AI Studio (free tier or pay-as-you-go billing).
    case apiKey(String)
    /// OAuth 2.0 bearer token from a Google Cloud OAuth Desktop client (`generative-language.retriever` scope).
    case bearerToken(String)
}

/// Sends photos to Google's official Gemini Developer REST API (`generateContent`)
/// with native structured JSON output.
public struct GeminiVision: Sendable {
    public static let baseURL = "https://generativelanguage.googleapis.com/v1beta"

    public static let presetModels: [(id: String, label: String)] = [
        ("gemini-helium", "Gemini Helium — high-quality multimodal & reasoning"),
        ("gemini-3-flash-preview", "Gemini 3 Flash Preview — fast next-gen model"),
        ("gemini-3-pro-preview", "Gemini 3 Pro Preview — flagship reasoning"),
        ("gemini-2.5-flash-lite", "Gemini 2.5 Flash-Lite — fastest, lowest cost (free tier)"),
        ("gemini-2.5-flash", "Gemini 2.5 Flash — balanced legacy Flash"),
        ("gemini-2.5-pro", "Gemini 2.5 Pro — detailed legacy Pro"),
        ("gemma-3-27b-it", "Gemma 3 27B — open-weight on AI Studio (high free quota)"),
        ("gemma-3-12b-it", "Gemma 3 12B — open-weight on AI Studio (fast free quota)"),
    ]

    /// Models that have rejected `thinkingConfig` with HTTP 400 in this session, cached so
    /// subsequent photos in a batch skip the wasted upload attempt.
    private static let unsupportedThinkingModels = Mutex<Set<String>>([])

    static func clearUnsupportedThinkingModelsCache() {
        unsupportedThinkingModels.withLock { $0.removeAll() }
    }

    public var credential: GeminiCredential
    public var model: String
    public var settings: VisionSettings
    private let session: URLSession

    public init(
        credential: GeminiCredential,
        model: String = "gemini-helium",
        settings: VisionSettings = VisionSettings(),
        session: URLSession = HardenedSession.vision
    ) {
        self.credential = credential
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.settings = settings
        self.session = session
    }

    /// Lists Gemini models available to the supplied credential that support `generateContent`.
    public static func listModels(
        credential: GeminiCredential,
        session: URLSession = HardenedSession.api
    ) async throws -> [String] {
        guard let url = URL(string: "\(baseURL)/models?pageSize=100") else {
            throw VisionError.malformed("invalid Gemini models URL")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyAuth(credential, to: &request)

        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 4 * 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse else {
            throw VisionError.malformed("no HTTP response from Gemini")
        }
        guard (200..<300).contains(http.statusCode) else {
            let json = try? JSONValue(data: data)
            let msg = json?["error"]["message"].string ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw VisionError.api(status: http.statusCode, message: HardenedSession.redactSensitiveText(msg))
        }

        let json = try JSONValue(data: data)
        let names = json["models"].array.compactMap { entry -> String? in
            let methods = entry["supportedGenerationMethods"].array.compactMap(\.string)
            guard methods.contains("generateContent"),
                  let fullName = entry["name"].string else { return nil }
            let short = fullName.hasPrefix("models/") ? String(fullName.dropFirst(7)) : fullName
            guard short.hasPrefix("gemini-") || short.hasPrefix("gemma-") else { return nil }
            return short
        }
        return names.sorted()
    }

    /// Sends a tiny text-only `generateContent` ping to verify that the selected model
    /// has active quota and works with the supplied credential.
    public static func testModel(
        credential: GeminiCredential,
        model: String,
        session: URLSession = HardenedSession.api
    ) async throws -> String {
        guard !model.isEmpty else {
            throw VisionError.providerUnavailable("Select a Gemini model first.")
        }
        guard let modelName = URLValidator.validatedGeminiModelName(model),
              let url = URL(string: "\(baseURL)/models/\(modelName):generateContent") else {
            throw VisionError.providerUnavailable("Invalid Gemini model name.")
        }

        let payload = GeminiGenerateRequest(
            systemInstruction: nil,
            contents: [.init(role: "user", parts: [.text("Reply with OK.")])],
            generationConfig: .init(
                temperature: 0,
                maxOutputTokens: 16,
                responseMimeType: nil,
                responseSchema: nil,
                thinkingConfig: nil
            )
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(credential, to: &request)
        request.httpBody = try ClaudeVision.encodeJSON(payload)
        request.timeoutInterval = 20

        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 4 * 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse else {
            throw VisionError.malformed("no HTTP response from Gemini")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw parseAPIError(status: http.statusCode, data: data, modelName: modelName)
        }
        return "Model \(modelName) responded and has active quota."
    }

    public func analyze(
        imageData: Data,
        mediaType: String = "image/jpeg",
        context: String = ""
    ) async throws -> (VisionAnalysis, Int, Int) {
        guard !model.isEmpty else {
            throw VisionError.providerUnavailable("Select a Gemini model in Settings → AI.")
        }
        guard let modelName = URLValidator.validatedGeminiModelName(model),
              let url = URL(string: "\(Self.baseURL)/models/\(modelName):generateContent") else {
            throw VisionError.providerUnavailable("Invalid Gemini model name.")
        }

        let normalizedModel = modelName.lowercased()
        let isGemma = normalizedModel.hasPrefix("gemma-")
        let thinkingUnsupported = Self.unsupportedThinkingModels.withLock { $0.contains(normalizedModel) }
        let thinking = (isGemma || thinkingUnsupported)
            ? nil
            : Self.thinkingConfig(for: modelName, level: settings.geminiThinkingLevel)
        // Encode image base64 once so fallback retries do not double-encode.
        let base64Image = imageData.base64EncodedString()

        do {
            return try await performAnalyze(
                url: url,
                modelName: modelName,
                isGemma: isGemma,
                thinkingConfig: thinking,
                base64Image: base64Image,
                mediaType: mediaType,
                context: context
            )
        } catch let VisionError.api(status, message)
            where status == 400 && thinking != nil && message.lowercased().contains("thinking") {
            // Cache this model as non-thinking so subsequent photos skip the rejected upload.
            Self.unsupportedThinkingModels.withLock { _ = $0.insert(normalizedModel) }
            return try await performAnalyze(
                url: url,
                modelName: modelName,
                isGemma: isGemma,
                thinkingConfig: nil,
                base64Image: base64Image,
                mediaType: mediaType,
                context: context
            )
        }
    }

    private func performAnalyze(
        url: URL,
        modelName: String,
        isGemma: Bool,
        thinkingConfig: GeminiGenerateRequest.GenerationConfig.ThinkingConfig?,
        base64Image: String,
        mediaType: String,
        context: String
    ) async throws -> (VisionAnalysis, Int, Int) {
        let userPrompt = ClaudeVision.buildUserPrompt(
            settings: settings,
            context: context,
            includeDisabledHints: isGemma
        )
        let payload: GeminiGenerateRequest
        if isGemma {
            // Gemma models on the Gemini Developer API reject `systemInstruction` and JSON `responseSchema`,
            // so fold the instructions and schema into the user prompt and extract JSON from the text.
            let schemaHint = """
            Respond ONLY with a single valid JSON object matching this exact structure (no markdown fences or extra text):
            {"summary": "...", "suggestedTitle": "...", "suggestedTags": ["..."], "subjects": ["..."], "quality": "...", "notes": "..."}
            """
            let combinedPrompt = "\(ClaudeVision.sharedSystemPrompt)\n\n\(userPrompt)\n\n\(schemaHint)"
            payload = GeminiGenerateRequest(
                systemInstruction: nil,
                contents: [
                    .init(
                        role: "user",
                        parts: [
                            .inlineData(mimeType: mediaType, base64: base64Image),
                            .text(combinedPrompt),
                        ]
                    ),
                ],
                generationConfig: .init(
                    temperature: 0.2,
                    maxOutputTokens: 2048,
                    responseMimeType: nil,
                    responseSchema: nil,
                    thinkingConfig: nil
                )
            )
        } else {
            let maxOutputTokens = Self.maxOutputTokens(
                for: modelName,
                level: settings.geminiThinkingLevel,
                thinkingConfig: thinkingConfig
            )
            payload = GeminiGenerateRequest(
                systemInstruction: .init(parts: [.text(ClaudeVision.sharedSystemPrompt)]),
                contents: [
                    .init(
                        role: "user",
                        parts: [
                            .inlineData(mimeType: mediaType, base64: base64Image),
                            .text(userPrompt),
                        ]
                    ),
                ],
                generationConfig: .init(
                    temperature: 0.2,
                    maxOutputTokens: maxOutputTokens,
                    responseMimeType: "application/json",
                    responseSchema: .visionAnalysis(for: settings),
                    thinkingConfig: thinkingConfig
                )
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        Self.applyAuth(credential, to: &request)
        request.httpBody = try ClaudeVision.encodeJSON(payload)
        request.timeoutInterval = 180

        let maxAttempts = 3
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let (data, response) = try await HardenedSession.uninterruptedData(
                for: request,
                session: session,
                maxBytes: 4 * 1024 * 1024
            )
            guard let http = response as? HTTPURLResponse else {
                throw VisionError.malformed("no HTTP response from Gemini")
            }

            if http.statusCode == 429 {
                let quota = Self.inspectQuotaError(data: data)
                // Don't waste time retrying when the project has zero quota (`limit: 0`) for this model.
                if !quota.isZeroLimit, attempt + 1 < maxAttempts {
                    let delay: Duration
                    if let retrySec = quota.retryDelaySeconds, retrySec > 0 {
                        delay = .seconds(min(retrySec + 0.5, 65))
                    } else {
                        delay = RetryPolicy.delay(for: http, attempt: attempt, baseSeconds: 4.0)
                    }
                    try await Task.sleep(for: delay)
                    continue
                }
                throw Self.parseAPIError(status: http.statusCode, data: data, modelName: modelName)
            }

            if (500...503).contains(http.statusCode), attempt + 1 < maxAttempts {
                try await Task.sleep(for: RetryPolicy.delay(for: http, attempt: attempt, baseSeconds: 1.5))
                continue
            }

            guard (200..<300).contains(http.statusCode) else {
                throw Self.parseAPIError(status: http.statusCode, data: data, modelName: modelName)
            }

            let json = try JSONValue(data: data)
            let inputTokens = json["usageMetadata"]["promptTokenCount"].int ?? 0
            // Thinking tokens are billed at the output token rate; include them for accurate cost reporting.
            let outputTokens = (json["usageMetadata"]["candidatesTokenCount"].int ?? 0)
                + (json["usageMetadata"]["thoughtsTokenCount"].int ?? 0)
            do {
                return (try Self.analysis(from: json), inputTokens, outputTokens)
            } catch {
                throw BilledVisionFailure(error: error, inputTokens: inputTokens, outputTokens: outputTokens)
            }
        }

        throw VisionError.malformed("Gemini request failed after retries")
    }

    private static func analysis(from json: JSONValue) throws -> VisionAnalysis {
        if let blockReason = json["promptFeedback"]["blockReason"].string, !blockReason.isEmpty {
            throw VisionError.refused("Blocked by Gemini safety filter (\(blockReason)).")
        }

        let candidate = json["candidates"][0]
        if let finish = candidate["finishReason"].string,
           finish == "SAFETY" || finish == "RECITATION" || finish == "PROHIBITED_CONTENT" {
            throw VisionError.refused("Gemini declined this image (\(finish)).")
        }

        // Skip internal reasoning/thought parts emitted by thinking models so only the JSON answer is parsed.
        let text = candidate["content"]["parts"].array
            .filter { $0["thought"].bool != true }
            .compactMap { $0["text"].string }
            .joined()
        guard !text.isEmpty else {
            if candidate["finishReason"].string == "MAX_TOKENS" {
                throw VisionError.malformed("Gemini hit the token limit before producing a response.")
            }
            throw VisionError.malformed("empty response from Gemini")
        }

        let cleaned = LocalServerVision.extractJSONObject(from: text)
        guard let responseData = cleaned.data(using: .utf8) else {
            throw VisionError.malformed("could not decode Gemini JSON")
        }

        do {
            return try ClaudeVision.decodeJSON(VisionAnalysis.self, from: responseData).sanitized()
        } catch {
            if candidate["finishReason"].string == "MAX_TOKENS" {
                throw VisionError.malformed("Gemini response was truncated (MAX_TOKENS).")
            }
            throw VisionError.malformed("could not decode Gemini JSON: \(error.localizedDescription)")
        }
    }

    private static func isLegacyNonThinkingModel(_ modelName: String) -> Bool {
        let lower = modelName.lowercased()
        return lower.hasPrefix("gemma-") || lower.hasPrefix("gemini-1.") || lower.hasPrefix("gemini-2.0")
    }

    private static func maxOutputTokens(
        for modelName: String,
        level: GeminiThinkingLevel,
        thinkingConfig: GeminiGenerateRequest.GenerationConfig.ThinkingConfig?
    ) -> Int {
        if let thinkingConfig {
            if let budget = thinkingConfig.thinkingBudget {
                if budget == 0 { return 2048 }
                return budget >= 4096 ? budget + 2048 : 4096
            }
            return 4096
        }
        if level == .auto, !isLegacyNonThinkingModel(modelName),
           !unsupportedThinkingModels.withLock({ $0.contains(modelName.lowercased()) }) {
            return 4096
        }
        return 2048
    }

    private static func thinkingConfig(
        for modelName: String,
        level: GeminiThinkingLevel
    ) -> GeminiGenerateRequest.GenerationConfig.ThinkingConfig? {
        guard level != .auto else { return nil }
        if isLegacyNonThinkingModel(modelName) {
            return nil
        }
        let lower = modelName.lowercased()
        if lower.hasPrefix("gemini-2.5") {
            let isPro = lower.contains("pro")
            let budget: Int
            switch level {
            case .auto: return nil
            case .minimal: budget = isPro ? 128 : 0
            case .low: budget = 512
            case .medium: budget = 2048
            case .high: budget = 8192
            }
            return .init(thinkingLevel: nil, thinkingBudget: budget)
        }
        return .init(thinkingLevel: level.rawValue, thinkingBudget: nil)
    }

    struct QuotaInspection: Sendable {
        let isZeroLimit: Bool
        let retryDelaySeconds: Double?
        let rawMessage: String
    }

    static func inspectQuotaError(data: Data) -> QuotaInspection {
        let json = try? JSONValue(data: data)
        let rawMessage = json?["error"]["message"].string ?? String(decoding: data.prefix(400), as: UTF8.self)
        let lower = rawMessage.lowercased()
        let isZeroLimit = lower.contains("limit: 0") || lower.contains("limit:0")

        var retrySeconds: Double?
        for detail in json?["error"]["details"].array ?? [] {
            if let delayStr = detail["retryDelay"].string {
                let cleaned = delayStr.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "s", with: "")
                if let parsed = Double(cleaned), parsed > 0 {
                    retrySeconds = parsed
                    break
                }
            }
        }
        return QuotaInspection(isZeroLimit: isZeroLimit, retryDelaySeconds: retrySeconds, rawMessage: rawMessage)
    }

    private static func parseAPIError(status: Int, data: Data, modelName: String) -> VisionError {
        let json = try? JSONValue(data: data)
        let rawMessage = HardenedSession.redactSensitiveText(
            json?["error"]["message"].string ?? String(decoding: data.prefix(400), as: UTF8.self)
        )

        if status == 429 {
            let quota = inspectQuotaError(data: data)
            if quota.isZeroLimit {
                return .api(
                    status: 429,
                    message: "Model \"\(modelName)\" has 0 free-tier quota on this API key. Pick a free-tier model in Settings → AI (such as gemini-2.5-flash-lite or gemma-3-27b-it) and click Test Model, or enable Pay-As-You-Go billing in Google AI Studio. (\(rawMessage))"
                )
            }
            return .api(
                status: 429,
                message: "Quota / rate limit exceeded for \"\(modelName)\". Wait a minute, try a higher-quota model (like gemini-2.5-flash-lite or gemma-3-27b-it), or check your limits in Google AI Studio. (\(rawMessage))"
            )
        }

        return .api(status: status, message: rawMessage)
    }

    private static func applyAuth(_ credential: GeminiCredential, to request: inout URLRequest) {
        switch credential {
        case let .apiKey(key):
            request.setValue(key.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "x-goog-api-key")
        case let .bearerToken(token):
            request.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
    }
}

// MARK: - Sanctioned Google Cloud OAuth 2.0 (PKCE + Loopback)

/// Standard OAuth 2.0 Authorization Code + PKCE flow for a user's own Google Cloud
/// Desktop OAuth client using the official `generative-language.retriever` scope.
public enum GoogleOAuthService {
    static let authorizeEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v2/userinfo"
    public static let scope = "https://www.googleapis.com/auth/generative-language.retriever openid email"

    public struct Pending: Sendable {
        public let authorizeURL: URL
        public let state: String
        public let codeVerifier: String
        public let redirectURI: String
        public let server: LoopbackServer
    }

    public static func begin(clientID: String) async throws -> Pending {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw VisionError.providerUnavailable("Enter your Google Cloud OAuth Client ID first.")
        }

        let verifier = try randomURLSafeString(byteCount: 32)
        let challenge = pkceChallenge(for: verifier)
        let state = try randomURLSafeString(byteCount: 16)

        let server = LoopbackServer()
        try await server.start()
        let redirectURI = server.callbackURL

        var components = URLComponents(string: authorizeEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: trimmedID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]

        return Pending(
            authorizeURL: components.url!,
            state: state,
            codeVerifier: verifier,
            redirectURI: redirectURI,
            server: server
        )
    }

    public static func completeViaLoopback(
        clientID: String,
        clientSecret: String,
        pending: Pending,
        session: URLSession = HardenedSession.api
    ) async throws -> GoogleOAuthToken {
        defer { pending.server.stop() }
        let expectedState = pending.state
        let params = try await pending.server.waitForCallback(matching: { $0["state"] == expectedState })
        let code = try validateCallbackParams(params, expectedState: expectedState)

        var bodyParams: [String: String] = [
            "client_id": clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            "code": code,
            "code_verifier": pending.codeVerifier,
            "grant_type": "authorization_code",
            "redirect_uri": pending.redirectURI,
        ]
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSecret.isEmpty {
            bodyParams["client_secret"] = trimmedSecret
        }

        var token = try await exchangeToken(params: bodyParams, existingRefresh: "", session: session)
        if let email = try? await fetchEmail(accessToken: token.accessToken, session: session) {
            token.email = email
        }
        return token
    }

    /// Validates OAuth loopback callback query parameters, checking CSRF `state` BEFORE inspecting `error`.
    static func validateCallbackParams(_ params: [String: String], expectedState: String) throws -> String {
        guard !expectedState.isEmpty, params["state"] == expectedState else {
            throw VisionError.providerUnavailable("Google sign-in state mismatch.")
        }
        if let error = params["error"] {
            throw VisionError.providerUnavailable("Google sign-in declined: \(error)")
        }
        guard let code = params["code"], !code.isEmpty else {
            throw VisionError.providerUnavailable("Google did not return an authorization code.")
        }
        return code
    }

    /// Renews an expired Google OAuth access token using its stored refresh token.
    public static func refresh(
        clientID: String,
        clientSecret: String,
        token: GoogleOAuthToken,
        session: URLSession = HardenedSession.api
    ) async throws -> GoogleOAuthToken {
        guard !token.refreshToken.isEmpty else {
            throw VisionError.providerUnavailable("Google session expired; sign in again in Settings → AI.")
        }
        var bodyParams: [String: String] = [
            "client_id": clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            "refresh_token": token.refreshToken,
            "grant_type": "refresh_token",
        ]
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSecret.isEmpty {
            bodyParams["client_secret"] = trimmedSecret
        }

        var refreshed = try await exchangeToken(params: bodyParams, existingRefresh: token.refreshToken, session: session)
        refreshed.email = token.email
        return refreshed
    }

    private static func exchangeToken(
        params: [String: String],
        existingRefresh: String,
        session: URLSession
    ) async throws -> GoogleOAuthToken {
        var request = URLRequest(url: URL(string: tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(OAuth1.query(from: params).utf8)
        request.timeoutInterval = 20

        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 4 * 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse else {
            throw VisionError.malformed("no HTTP response from Google OAuth")
        }
        let parsedJSON = try? JSONValue(data: data)
        guard (200..<300).contains(http.statusCode) else {
            let rawMsg = parsedJSON?["error_description"].string
                ?? parsedJSON?["error"].string
                ?? String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = rawMsg.isEmpty ? "OAuth token exchange failed" : HardenedSession.redactSensitiveText(rawMsg)
            throw VisionError.api(status: http.statusCode, message: msg)
        }
        guard let json = parsedJSON,
              let accessToken = json["access_token"].string, !accessToken.isEmpty else {
            throw VisionError.malformed("Google OAuth returned an unexpected response without an access token.")
        }

        let rawExpires = json["expires_in"].double ?? 3600
        let expiresIn = (rawExpires.isFinite && rawExpires > 0) ? min(rawExpires, 86400 * 30) : 3600
        let refresh = json["refresh_token"].string ?? existingRefresh
        return GoogleOAuthToken(
            accessToken: accessToken,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(expiresIn)
        )
    }

    private static func fetchEmail(accessToken: String, session: URLSession) async throws -> String? {
        var request = URLRequest(url: URL(string: userInfoEndpoint)!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 4 * 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return try JSONValue(data: data)["email"].string
    }

    static func pkceChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    static func randomURLSafeString(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw VisionError.providerUnavailable("CSPRNG failure (\(status))")
        }
        return base64URLEncode(Data(bytes))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Strongly-typed Gemini Request Payload

private struct GeminiGenerateRequest: Encodable, Sendable {
    struct Content: Encodable, Sendable {
        let role: String?
        let parts: [Part]

        init(role: String? = nil, parts: [Part]) {
            self.role = role
            self.parts = parts
        }
    }

    enum Part: Encodable, Sendable {
        case text(String)
        case inlineData(mimeType: String, base64: String)

        private enum CodingKeys: String, CodingKey { case text, inlineData }
        private struct InlineBlob: Encodable {
            let mimeType: String
            let data: String
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .text(s):
                try c.encode(s, forKey: .text)
            case let .inlineData(mimeType, base64):
                try c.encode(InlineBlob(mimeType: mimeType, data: base64), forKey: .inlineData)
            }
        }
    }

    struct GenerationConfig: Encodable, Sendable {
        struct Schema: Encodable, Sendable {
            struct Property: Encodable, Sendable {
                struct Item: Encodable, Sendable { let type: String }
                let type: String
                let items: Item?
                static let string = Property(type: "STRING", items: nil)
                static let stringArray = Property(type: "ARRAY", items: Item(type: "STRING"))
            }

            let type = "OBJECT"
            let properties: [String: Property]
            let required: [String]

            static func visionAnalysis(for settings: VisionSettings) -> Schema {
                var properties: [String: Property] = ["subjects": .stringArray]
                var required: [String] = ["subjects"]
                if settings.describe {
                    properties["summary"] = .string
                    required.append("summary")
                }
                if settings.suggestTitle {
                    properties["suggestedTitle"] = .string
                    required.append("suggestedTitle")
                }
                if settings.suggestTags {
                    properties["suggestedTags"] = .stringArray
                    required.append("suggestedTags")
                }
                if settings.assessQuality {
                    properties["quality"] = .string
                    properties["notes"] = .string
                    required.append(contentsOf: ["quality", "notes"])
                }
                return Schema(properties: properties, required: required)
            }
        }

        struct ThinkingConfig: Encodable, Sendable {
            let thinkingLevel: String?
            let thinkingBudget: Int?
        }

        let temperature: Double
        let maxOutputTokens: Int?
        let responseMimeType: String?
        let responseSchema: Schema?
        let thinkingConfig: ThinkingConfig?
    }

    let systemInstruction: Content?
    let contents: [Content]
    let generationConfig: GenerationConfig
}
