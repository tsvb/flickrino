import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum VisionProvider: String, CaseIterable, Sendable, Codable, Identifiable {
    case appleOnDevice
    case applePrivateCloud
    case gemini
    case claude
    case localServer

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .appleOnDevice: return "Apple On-Device (macOS)"
        case .applePrivateCloud: return "Apple Private Cloud Compute"
        case .gemini: return "Google Gemini"
        case .claude: return "Anthropic Claude"
        case .localServer: return "Open-Weight Local (Gemma 3 / Ollama / LM Studio)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .appleOnDevice: return "Apple On-Device"
        case .applePrivateCloud: return "Apple Private Cloud"
        case .gemini: return "Google Gemini"
        case .claude: return "Claude"
        case .localServer: return "Open-Weight Local"
        }
    }

    public var isFree: Bool {
        switch self {
        case .appleOnDevice, .applePrivateCloud, .localServer: return true
        case .gemini, .claude: return false
        }
    }
}

/// Supported sanctioned authentication methods for the Google Gemini Developer API.
public enum GeminiAuthMode: String, CaseIterable, Sendable, Codable, Identifiable {
    case apiKey
    case googleOAuth

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .apiKey: return "API Key (Google AI Studio)"
        case .googleOAuth: return "Google Cloud OAuth 2.0"
        }
    }
}

/// Reasoning/thinking budget for Google Gemini models.
/// Lower levels dramatically cut latency and output token cost for photo tagging.
public enum GeminiThinkingLevel: String, CaseIterable, Sendable, Codable, Identifiable {
    case auto
    case minimal
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "Auto (model default)"
        case .minimal: return "Minimal — fastest & cheapest"
        case .low: return "Low — recommended for photos"
        case .medium: return "Medium — balanced"
        case .high: return "High — deepest critique"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "auto"
        case .minimal: return "minimal"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        }
    }
}

public struct VisionSettings: Sendable, Codable, Equatable {
    public var provider: VisionProvider
    /// Model IDs are documented at docs.claude.com; Opus 5 is the current default.
    public var model: String
    /// One of low, medium, high, xhigh, max — controls how hard Claude thinks.
    public var effort: String
    /// Official Gemini Developer API auth mode (AI Studio API key or Google Cloud OAuth 2.0).
    public var geminiAuthMode: GeminiAuthMode
    /// Gemini model identifier (e.g., `gemini-helium`, `gemini-2.5-flash-lite`, or any detected model).
    public var geminiModel: String
    /// Reasoning effort for Gemini thinking models (`low` saves significant cost & latency on Helium/3.x).
    public var geminiThinkingLevel: GeminiThinkingLevel
    /// Base URL for an OpenAI-compatible local server (Ollama, LM Studio, MLX-VLM).
    public var localServerURL: String
    /// Open-weight model identifier exposed by the local server (e.g., `gemma3:12b`, `qwen2.5vl:7b`).
    public var localServerModel: String
    public var describe: Bool
    public var suggestTitle: Bool
    public var suggestTags: Bool
    public var assessQuality: Bool
    /// Vision models downsample anything larger, so sending more pixels just wastes bandwidth/tokens.
    public var maxImageDimension: Int
    public var extraInstructions: String

    public init(
        provider: VisionProvider = .appleOnDevice,
        model: String = "claude-opus-5",
        effort: String = "medium",
        geminiAuthMode: GeminiAuthMode = .apiKey,
        geminiModel: String = "gemini-helium",
        geminiThinkingLevel: GeminiThinkingLevel = .low,
        localServerURL: String = "http://127.0.0.1:11434/v1",
        localServerModel: String = "gemma3:12b",
        describe: Bool = true,
        suggestTitle: Bool = true,
        suggestTags: Bool = true,
        assessQuality: Bool = true,
        maxImageDimension: Int = 1568,
        extraInstructions: String = ""
    ) {
        self.provider = provider
        self.model = model
        self.effort = effort
        self.geminiAuthMode = geminiAuthMode
        self.geminiModel = geminiModel
        self.geminiThinkingLevel = geminiThinkingLevel
        self.localServerURL = localServerURL
        self.localServerModel = localServerModel
        self.describe = describe
        self.suggestTitle = suggestTitle
        self.suggestTags = suggestTags
        self.assessQuality = assessQuality
        self.maxImageDimension = maxImageDimension
        self.extraInstructions = extraInstructions
    }

    /// Backward-compatible decoding so previously saved settings still load cleanly.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(VisionProvider.self, forKey: .provider) ?? .claude
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? "claude-opus-5"
        effort = try c.decodeIfPresent(String.self, forKey: .effort) ?? "medium"
        geminiAuthMode = try c.decodeIfPresent(GeminiAuthMode.self, forKey: .geminiAuthMode) ?? .apiKey
        geminiModel = try c.decodeIfPresent(String.self, forKey: .geminiModel) ?? "gemini-helium"
        geminiThinkingLevel = try c.decodeIfPresent(GeminiThinkingLevel.self, forKey: .geminiThinkingLevel) ?? .low
        localServerURL = try c.decodeIfPresent(String.self, forKey: .localServerURL) ?? "http://127.0.0.1:11434/v1"
        localServerModel = try c.decodeIfPresent(String.self, forKey: .localServerModel) ?? "gemma3:12b"
        describe = try c.decodeIfPresent(Bool.self, forKey: .describe) ?? true
        suggestTitle = try c.decodeIfPresent(Bool.self, forKey: .suggestTitle) ?? true
        suggestTags = try c.decodeIfPresent(Bool.self, forKey: .suggestTags) ?? true
        assessQuality = try c.decodeIfPresent(Bool.self, forKey: .assessQuality) ?? true
        maxImageDimension = try c.decodeIfPresent(Int.self, forKey: .maxImageDimension) ?? 1568
        extraInstructions = try c.decodeIfPresent(String.self, forKey: .extraInstructions) ?? ""
    }

    public var activeModelID: String {
        switch provider {
        case .appleOnDevice: return "apple-on-device"
        case .applePrivateCloud: return "apple-private-cloud"
        case .gemini: return geminiModel
        case .claude: return model
        case .localServer: return "local:\(localServerModel)"
        }
    }

    public var activeSummaryLabel: String {
        switch provider {
        case .appleOnDevice: return "Apple On-Device"
        case .applePrivateCloud: return "Apple Private Cloud"
        case .gemini:
            if geminiModel.isEmpty { return "Google Gemini" }
            if geminiThinkingLevel != .auto && !geminiModel.lowercased().hasPrefix("gemma-") {
                return "\(geminiModel) · \(geminiThinkingLevel.shortLabel) thinking"
            }
            return geminiModel
        case .claude: return "\(model) · \(effort) effort"
        case .localServer: return localServerModel.isEmpty ? "Open-Weight Local" : "Local · \(localServerModel)"
        }
    }

    public static let availableModels = [
        ("claude-opus-5", "Opus 5 — most capable"),
        ("claude-sonnet-5", "Sonnet 5 — faster, cheaper"),
        ("claude-haiku-4-5", "Haiku 4.5 — cheapest"),
    ]

    public static let availableEfforts = ["low", "medium", "high", "xhigh", "max"]
}

public struct VisionAnalysis: Sendable, Codable, Equatable {
    public var summary: String
    public var suggestedTitle: String
    public var suggestedTags: [String]
    public var subjects: [String]
    public var quality: String
    public var notes: String

    public init(
        summary: String = "",
        suggestedTitle: String = "",
        suggestedTags: [String] = [],
        subjects: [String] = [],
        quality: String = "",
        notes: String = ""
    ) {
        self.summary = summary
        self.suggestedTitle = suggestedTitle
        self.suggestedTags = suggestedTags
        self.subjects = subjects
        self.quality = quality
        self.notes = notes
    }

    /// Lenient decoding so models that omit empty fields or return null still decode cleanly.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        suggestedTitle = try c.decodeIfPresent(String.self, forKey: .suggestedTitle) ?? ""
        suggestedTags = try c.decodeIfPresent([String].self, forKey: .suggestedTags) ?? []
        subjects = try c.decodeIfPresent([String].self, forKey: .subjects) ?? []
        quality = try c.decodeIfPresent(String.self, forKey: .quality) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}

public struct VisionResult: Sendable, Identifiable {
    public var photo: Photo
    public var analysis: VisionAnalysis?
    public var error: String?
    public var model: String
    public var inputTokens: Int
    public var outputTokens: Int

    public init(
        photo: Photo,
        analysis: VisionAnalysis? = nil,
        error: String? = nil,
        model: String = "",
        inputTokens: Int = 0,
        outputTokens: Int = 0
    ) {
        self.photo = photo
        self.analysis = analysis
        self.error = error
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    public var id: String { photo.id }
}

/// Sends photos to the Claude Messages API for content analysis.
///
/// Swift has no official Anthropic SDK, so this speaks the REST API directly.
public struct ClaudeVision: Sendable {
    public static let endpoint = "https://api.anthropic.com/v1/messages"
    public static let apiVersion = "2023-06-01"
    /// Opts into server-side refusal fallbacks: if a safety classifier declines a
    /// request, the API silently re-runs it on a suitable fallback model instead
    /// of handing back an unusable refusal.
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    public var apiKey: String
    public var settings: VisionSettings
    private let session: URLSession

    public init(
        apiKey: String,
        settings: VisionSettings = VisionSettings(),
        session: URLSession = .shared
    ) {
        self.apiKey = apiKey
        self.settings = settings
        self.session = session
    }

    public func analyze(imageData: Data, mediaType: String = "image/jpeg", context: String = "") async throws -> (VisionAnalysis, Int, Int) {
        let isHaiku = settings.model.hasPrefix("claude-haiku")
        let payload = MessagesRequest(
            model: settings.model,
            max_tokens: 16000,
            system: [.init(type: "text", text: systemPrompt, cache_control: .init(type: "ephemeral"))],
            messages: [
                .init(
                    role: "user",
                    content: [
                        .image(mediaType: mediaType, base64: imageData.base64EncodedString()),
                        .text(prompt(context: context)),
                    ]
                ),
            ],
            thinking: isHaiku ? nil : .init(type: "adaptive"),
            output_config: .init(
                effort: isHaiku ? nil : settings.effort,
                format: .init(type: "json_schema", schema: .visionAnalysis)
            ),
            fallbacks: "default"
        )

        var request = URLRequest(url: URL(string: Self.endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONEncoder().encode(payload)
        request.timeoutInterval = 180

        let maxAttempts = 3
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw VisionError.malformed("no HTTP response")
            }

            let isRetryable = http.statusCode == 429 || http.statusCode == 529 || (500...503).contains(http.statusCode)
            if isRetryable, attempt + 1 < maxAttempts {
                try await Task.sleep(for: RetryPolicy.delay(for: http, attempt: attempt, baseSeconds: 1.5))
                continue
            }

            guard (200..<300).contains(http.statusCode) else {
                let json = try? JSONValue(data: data)
                let message = json?["error"]["message"].string ?? String(decoding: data.prefix(400), as: UTF8.self)
                throw VisionError.api(status: http.statusCode, message: message)
            }

            let json = try JSONValue(data: data)
            // Check the stop reason before touching content — a refused turn carries no answer.
            if json["stop_reason"].string == "refusal" {
                throw VisionError.refused(json["stop_details"]["explanation"].string ?? "the model declined to analyze this image")
            }

            let text = json["content"].array
                .filter { $0["type"].string == "text" }
                .compactMap { $0["text"].string }
                .joined()
            guard let responseData = text.data(using: .utf8), !text.isEmpty else {
                throw VisionError.malformed("empty response body")
            }

            let analysis = try JSONDecoder().decode(VisionAnalysis.self, from: responseData)
            return (
                analysis,
                json["usage"]["input_tokens"].int ?? 0,
                json["usage"]["output_tokens"].int ?? 0
            )
        }

        throw VisionError.malformed("request failed after retries")
    }

    private var systemPrompt: String {
        Self.sharedSystemPrompt
    }

    public static let sharedSystemPrompt = """
        You analyze photographs for a photographer organizing their personal Flickr library. \
        Be concrete, concise, and factual: name what is actually visible instead of using vague or \
        poetic language, and never guess locations or identities not supported by the image or context. \
        Tags must be lowercase, concise search concepts (subjects, setting, lighting, weather, style) — \
        no camera brands, no generic filler like "photo" or "image", and avoid duplicating existing tags. \
        Titles must be short, plain, and descriptive (ignore camera filenames like IMG_ or DSC_). \
        Leave any unused or non-applicable field as an empty string or empty list.
        """

    private func prompt(context: String) -> String {
        Self.buildUserPrompt(settings: settings, context: context, includeDisabledHints: true)
    }

    public static func buildUserPrompt(
        settings: VisionSettings,
        context: String,
        includeDisabledHints: Bool = true
    ) -> String {
        var wanted: [String] = []
        if settings.describe {
            wanted.append("- summary: 1–2 concise sentences describing what is in the frame (subject, setting, lighting)")
        }
        if settings.suggestTitle {
            wanted.append("- suggestedTitle: a short, plain title under 55 characters")
        }
        if settings.suggestTags {
            wanted.append("- suggestedTags: 6 to 12 specific lowercase search tags (complementing any existing tags)")
        }
        wanted.append("- subjects: 1 to 4 primary subjects as short noun phrases")
        if settings.assessQuality {
            wanted.append("- quality: one brief sentence on sharpness, exposure, and composition")
            wanted.append("- notes: genuine technical flaws only (clipped highlights, motion blur, tilted horizon, distractions) — leave empty if none")
        }

        var lines = ["Analyze this photograph and return:", wanted.joined(separator: "\n")]
        if !context.isEmpty {
            lines.append("Existing metadata for reference (do not copy verbatim or echo filenames):\n\(context)")
        }
        if !settings.extraInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Photographer instructions:\n\(settings.extraInstructions)")
        }
        if includeDisabledHints {
            let omitted = ["summary", "suggestedTitle", "suggestedTags", "quality", "notes"]
                .filter { field in !wanted.contains(where: { $0.contains(field) }) }
            if !omitted.isEmpty {
                lines.append("Leave empty: \(omitted.joined(separator: ", ")).")
            }
        }
        return lines.joined(separator: "\n\n")
    }
}

// MARK: - Strongly-typed Anthropic request payload (Swift 6 Sendable)

private struct MessagesRequest: Encodable, Sendable {
    struct SystemBlock: Encodable, Sendable {
        struct CacheControl: Encodable, Sendable { let type: String }
        let type: String
        let text: String
        let cache_control: CacheControl?
    }

    struct Message: Encodable, Sendable {
        let role: String
        let content: [ContentBlock]
    }

    enum ContentBlock: Encodable, Sendable {
        case text(String)
        case image(mediaType: String, base64: String)

        private enum CodingKeys: String, CodingKey { case type, text, source }
        private struct ImageSource: Encodable {
            let type: String
            let media_type: String
            let data: String
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .text(text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
            case let .image(mediaType, base64):
                try container.encode("image", forKey: .type)
                try container.encode(ImageSource(type: "base64", media_type: mediaType, data: base64), forKey: .source)
            }
        }
    }

    struct Thinking: Encodable, Sendable { let type: String }

    struct OutputConfig: Encodable, Sendable {
        struct Format: Encodable, Sendable {
            let type: String
            let schema: ResponseSchema
        }
        let effort: String?
        let format: Format
    }

    struct ResponseSchema: Encodable, Sendable {
        struct Property: Encodable, Sendable {
            struct Item: Encodable, Sendable { let type: String }
            let type: String
            let items: Item?
            static let string = Property(type: "string", items: nil)
            static let stringArray = Property(type: "array", items: Item(type: "string"))
        }

        let type = "object"
        let properties: [String: Property]
        let required: [String]
        let additionalProperties = false

        static let visionAnalysis = ResponseSchema(
            properties: [
                "summary": .string,
                "suggestedTitle": .string,
                "suggestedTags": .stringArray,
                "subjects": .stringArray,
                "quality": .string,
                "notes": .string,
            ],
            required: ["summary", "suggestedTitle", "suggestedTags", "subjects", "quality", "notes"]
        )
    }

    let model: String
    let max_tokens: Int
    let system: [SystemBlock]
    let messages: [Message]
    let thinking: Thinking?
    let output_config: OutputConfig
    let fallbacks: String
}

public enum VisionError: LocalizedError {
    case noAPIKey
    case providerUnavailable(String)
    case api(status: Int, message: String)
    case refused(String)
    case malformed(String)
    case imageUnreadable

    public var errorDescription: String? {
        switch self {
        case .noAPIKey:
            return "Add an Anthropic API key in Settings to use Claude."
        case let .providerUnavailable(detail):
            return detail
        case let .api(status, message):
            return "AI provider error \(status): \(message)"
        case let .refused(detail):
            return "The model declined this image: \(detail)"
        case let .malformed(detail):
            return "Unexpected response from AI model: \(detail)"
        case .imageUnreadable:
            return "Could not read that image."
        }
    }
}

/// Downscales and re-encodes images before analysis.
public enum ImagePreparer {
    public static func cgImage(from data: Data, maxDimension: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    public static func jpegData(from data: Data, maxDimension: Int) -> Data? {
        // Fast path: if the source is already an upright JPEG within `maxDimension`,
        // pass it straight through to avoid double-JPEG compression and CPU overhead.
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let uti = CGImageSourceGetType(source) as String?,
           uti == UTType.jpeg.identifier,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           max(width, height) <= maxDimension {
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            if orientation == 1 {
                return data
            }
        }

        guard let image = cgImage(from: data, maxDimension: maxDimension) else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
