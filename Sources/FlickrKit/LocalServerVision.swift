import Foundation
import Synchronization

/// Speaks the OpenAI-compatible `/chat/completions` vision protocol used by open-weight
/// local macOS model runners (Ollama, LM Studio, mlx-vlm, llama.cpp server).
public struct LocalServerVision: Sendable {
    public struct RunnerPreset: Sendable, Identifiable {
        public let id: String
        public let label: String
        public let baseURL: String
        public let hint: String
    }

    public struct ModelPreset: Sendable, Identifiable {
        public let id: String
        public let label: String
        public let family: String
        public let ollamaPullCommand: String
    }

    public static let runnerPresets: [RunnerPreset] = [
        RunnerPreset(
            id: "ollama",
            label: "Ollama",
            baseURL: "http://127.0.0.1:11434/v1",
            hint: "Run `ollama pull gemma3:12b` to install Google's open-weight Gemma 3 vision model."
        ),
        RunnerPreset(
            id: "lmstudio",
            label: "LM Studio",
            baseURL: "http://127.0.0.1:1234/v1",
            hint: "Load a Gemma 3 or Qwen 2.5 VL GGUF/MLX model in LM Studio and start the local server."
        ),
        RunnerPreset(
            id: "mlxvlm",
            label: "MLX-VLM",
            baseURL: "http://127.0.0.1:8080/v1",
            hint: "Start an Apple Silicon MLX vision server (e.g. mlx-community/gemma-3-12b-it-4bit)."
        ),
    ]

    public static let openWeightPresets: [ModelPreset] = [
        ModelPreset(id: "gemma3:12b", label: "Gemma 3 12B (Google — balanced)", family: "Gemma 3", ollamaPullCommand: "ollama pull gemma3:12b"),
        ModelPreset(id: "gemma3:4b", label: "Gemma 3 4B (Google — fast, 8–16 GB RAM)", family: "Gemma 3", ollamaPullCommand: "ollama pull gemma3:4b"),
        ModelPreset(id: "gemma3:27b", label: "Gemma 3 27B (Google — highest detail, 24 GB+ RAM)", family: "Gemma 3", ollamaPullCommand: "ollama pull gemma3:27b"),
        ModelPreset(id: "qwen2.5vl:7b", label: "Qwen 2.5 VL 7B (strong OCR & detail)", family: "Qwen", ollamaPullCommand: "ollama pull qwen2.5vl:7b"),
        ModelPreset(id: "llama3.2-vision:11b", label: "Llama 3.2 Vision 11B (Meta)", family: "Llama", ollamaPullCommand: "ollama pull llama3.2-vision:11b"),
        ModelPreset(id: "minicpm-v", label: "MiniCPM-V (compact & fast)", family: "MiniCPM", ollamaPullCommand: "ollama pull minicpm-v"),
    ]

    /// Targets (`"<normalizedBaseURL>|<model>"`) that rejected `response_format` with HTTP 400/422,
    /// cached so subsequent photos in a batch skip the wasted upload attempt.
    private static let unsupportedResponseFormatTargets = Mutex<Set<String>>([])

    static func clearUnsupportedResponseFormatCache() {
        unsupportedResponseFormatTargets.withLock { $0.removeAll() }
    }

    public var baseURL: String
    public var model: String
    public var settings: VisionSettings
    private let rawBaseURL: String
    private let allowRemoteHTTPSOverride: Bool?
    private let session: URLSession

    public init(
        baseURL: String,
        model: String,
        settings: VisionSettings = VisionSettings(),
        allowRemoteHTTPS: Bool? = nil,
        session: URLSession = HardenedSession.vision
    ) {
        let remoteAllowed = allowRemoteHTTPS ?? settings.allowRemoteLocalServerHTTPS
        self.rawBaseURL = baseURL
        self.allowRemoteHTTPSOverride = allowRemoteHTTPS
        self.baseURL = Self.normalizeBaseURL(baseURL, allowRemoteHTTPS: remoteAllowed)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.settings = settings
        self.session = session
    }

    /// Validates and normalizes user-entered URLs (e.g. `http://127.0.0.1:11434` -> `http://127.0.0.1:11434/v1`).
    /// Returns an empty string if the URL fails `URLValidator.validateLocalServerURL`.
    public static func normalizeBaseURL(_ raw: String, allowRemoteHTTPS: Bool = false) -> String {
        let validation = URLValidator.validateLocalServerURL(raw, allowRemoteHTTPS: allowRemoteHTTPS)
        guard let validURL = validation.url else { return "" }
        let trimmed = validURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasSuffix("/v1") { return trimmed }
        if validURL.path.isEmpty || validURL.path == "/" {
            return "\(trimmed)/v1"
        }
        return trimmed
    }

    /// Queries `GET <baseURL>/models` (with automatic fallback to Ollama's `/api/tags`)
    /// to auto-discover open-weight models installed on the local runner.
    public static func listModels(
        baseURL: String,
        allowRemoteHTTPS: Bool = false,
        session: URLSession = HardenedSession.api
    ) async throws -> [String] {
        let validation = URLValidator.validateLocalServerURL(baseURL, allowRemoteHTTPS: allowRemoteHTTPS)
        if case let .invalid(reason) = validation {
            throw VisionError.providerUnavailable(reason)
        }
        let normalized = normalizeBaseURL(baseURL, allowRemoteHTTPS: allowRemoteHTTPS)
        guard !normalized.isEmpty, let openAIURL = URL(string: "\(normalized)/models") else {
            throw VisionError.providerUnavailable("Invalid local server URL.")
        }

        var request = URLRequest(url: openAIURL)
        request.timeoutInterval = 8
        if let (data, response) = try? await HardenedSession.boundedData(
               for: request,
               session: session,
               maxBytes: 4 * 1024 * 1024
           ),
           let http = response as? HTTPURLResponse,
           (200..<300).contains(http.statusCode),
           let json = try? JSONValue(data: data) {
            let models = json["data"].array.compactMap { $0["id"].string }.sorted()
            if !models.isEmpty { return models }
        }

        // Fallback to Ollama native `/api/tags` when `/v1/models` is unavailable or empty.
        let ollamaRoot = normalized.hasSuffix("/v1") ? String(normalized.dropLast(3)) : normalized
        if let tagsURL = URL(string: "\(ollamaRoot)/api/tags") {
            var tagsReq = URLRequest(url: tagsURL)
            tagsReq.timeoutInterval = 8
            if let (data, response) = try? await HardenedSession.boundedData(
                   for: tagsReq,
                   session: session,
                   maxBytes: 4 * 1024 * 1024
               ),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONValue(data: data) {
                return json["models"].array.compactMap { $0["name"].string }.sorted()
            }
        }

        throw VisionError.providerUnavailable("Could not reach local model server at \(normalized). Make sure Ollama or LM Studio is running.")
    }

    public func analyze(
        imageData: Data,
        mediaType: String = "image/jpeg",
        context: String = ""
    ) async throws -> (VisionAnalysis, Int, Int) {
        let effectiveRemoteHTTPS = allowRemoteHTTPSOverride ?? settings.allowRemoteLocalServerHTTPS
        let candidateURL = baseURL.isEmpty ? rawBaseURL : baseURL
        let validation = URLValidator.validateLocalServerURL(candidateURL, allowRemoteHTTPS: effectiveRemoteHTTPS)
        if case let .invalid(reason) = validation {
            throw VisionError.providerUnavailable(reason)
        }
        let normalizedBase = Self.normalizeBaseURL(candidateURL, allowRemoteHTTPS: effectiveRemoteHTTPS)
        guard !normalizedBase.isEmpty, !model.isEmpty,
              let url = URL(string: "\(normalizedBase)/chat/completions") else {
            throw VisionError.providerUnavailable("Configure a local server URL and open-weight model name in Settings → AI.")
        }

        let schemaHint = """
        Respond ONLY with a single valid JSON object matching this exact structure (no markdown code fences):
        {"summary": "...", "suggestedTitle": "...", "suggestedTags": ["..."], "subjects": ["..."], "quality": "...", "notes": "..."}
        """
        let userText = "\(ClaudeVision.buildUserPrompt(settings: settings, context: context))\n\n\(schemaHint)"
        let dataURL = "data:\(mediaType);base64,\(imageData.base64EncodedString())"

        let targetKey = "\(normalizedBase)|\(model)"
        let skipResponseFormat = Self.unsupportedResponseFormatTargets.withLock { $0.contains(targetKey) }
        if skipResponseFormat {
            return try await sendRequest(
                url: url,
                dataURL: dataURL,
                userText: userText,
                includeResponseFormat: false
            )
        }

        // Try with json_object response_format first; if a local runner rejects it (HTTP 400/422),
        // cache the target and retry automatically without response_format.
        do {
            return try await sendRequest(
                url: url,
                dataURL: dataURL,
                userText: userText,
                includeResponseFormat: true
            )
        } catch let VisionError.api(status, _) where status == 400 || status == 422 {
            Self.unsupportedResponseFormatTargets.withLock { _ = $0.insert(targetKey) }
            return try await sendRequest(
                url: url,
                dataURL: dataURL,
                userText: userText,
                includeResponseFormat: false
            )
        }
    }

    private func sendRequest(
        url: URL,
        dataURL: String,
        userText: String,
        includeResponseFormat: Bool
    ) async throws -> (VisionAnalysis, Int, Int) {
        let payload = OpenAIChatRequest(
            model: model,
            messages: [
                .init(role: "system", content: .text(ClaudeVision.sharedSystemPrompt)),
                .init(
                    role: "user",
                    content: .parts([
                        .imageURL(dataURL),
                        .text(userText),
                    ])
                ),
            ],
            temperature: 0.2,
            max_tokens: 4096,
            response_format: includeResponseFormat ? .init(type: "json_object") : nil
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ClaudeVision.encodeJSON(payload)
        request.timeoutInterval = 240

        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 4 * 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse else {
            throw VisionError.malformed("no HTTP response from local server")
        }
        guard (200..<300).contains(http.statusCode) else {
            let json = try? JSONValue(data: data)
            let msg = json?["error"]["message"].string ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw VisionError.api(status: http.statusCode, message: HardenedSession.redactSensitiveText(msg))
        }

        let json = try JSONValue(data: data)
        if json["choices"][0]["finish_reason"].string == "length" {
            throw VisionError.truncated("Try another model, or ask for fewer fields in Settings → AI.")
        }
        guard let rawContent = json["choices"][0]["message"]["content"].string, !rawContent.isEmpty else {
            throw VisionError.malformed("empty response from local model")
        }

        let cleanedJSON = Self.extractJSONObject(from: rawContent)
        guard let payloadData = cleanedJSON.data(using: .utf8) else {
            throw VisionError.malformed("could not decode local model JSON")
        }
        let analysis = try ClaudeVision.decodeJSON(VisionAnalysis.self, from: payloadData).sanitized()
        return (
            analysis,
            json["usage"]["prompt_tokens"].int ?? 0,
            json["usage"]["completion_tokens"].int ?? 0
        )
    }

    /// Strips optional ```json fences or leading prose that smaller open-weight models sometimes emit.
    static func extractJSONObject(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}") {
            return String(trimmed[start...end])
        }
        return trimmed
    }
}

private struct OpenAIChatRequest: Encodable, Sendable {
    struct Message: Encodable, Sendable {
        let role: String
        let content: Content
    }

    enum Content: Encodable, Sendable {
        case text(String)
        case parts([Part])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .text(s): try container.encode(s)
            case let .parts(p): try container.encode(p)
            }
        }
    }

    enum Part: Encodable, Sendable {
        case text(String)
        case imageURL(String)

        private enum CodingKeys: String, CodingKey { case type, text, image_url }
        private struct ImageURLObject: Encodable { let url: String }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .text(t):
                try container.encode("text", forKey: .type)
                try container.encode(t, forKey: .text)
            case let .imageURL(url):
                try container.encode("image_url", forKey: .type)
                try container.encode(ImageURLObject(url: url), forKey: .image_url)
            }
        }
    }

    struct ResponseFormat: Encodable, Sendable { let type: String }

    let model: String
    let messages: [Message]
    let temperature: Double
    let max_tokens: Int
    let response_format: ResponseFormat?
}
