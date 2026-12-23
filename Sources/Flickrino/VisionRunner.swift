import FlickrKit
import Foundation

/// Immutable, `Sendable` snapshot of provider credentials and settings for off-main batch runs.
struct VisionExecutionContext: Sendable {
    var anthropicKey: String
    var geminiCredential: GeminiCredential?
    var settings: VisionSettings
}

/// Shared plumbing for single and batch AI vision analysis across all providers
/// (Apple On-Device, Apple Private Cloud Compute, Google Gemini, Anthropic Claude, and Open-Weight Local).
enum VisionRunner {
    static func analyze(photo: Photo, context exec: VisionExecutionContext) async -> VisionResult {
        let settings = exec.settings
        let modelID = settings.activeModelID

        if settings.provider == .claude && exec.anthropicKey.isEmpty {
            return VisionResult(photo: photo, error: VisionError.noAPIKey.localizedDescription, model: modelID)
        }
        if settings.provider == .gemini && exec.geminiCredential == nil {
            return VisionResult(
                photo: photo,
                error: "Configure a Gemini API key or Google Cloud OAuth sign-in in Settings → AI.",
                model: modelID
            )
        }

        // Large (1024px) is already under vision model resize thresholds, so this is the
        // fastest fetch that still preserves fine detail.
        guard let url = photo.url(size: .large) ?? photo.url(size: .medium) else {
            return VisionResult(photo: photo, error: "No downloadable size for this photo.", model: modelID)
        }

        let promptContext = describeContext(photo)

        do {
            let raw = try await ImageStore.shared.data(for: url)
            let outcome: (VisionAnalysis, Int, Int)

            switch settings.provider {
            case .appleOnDevice:
                outcome = try await Task.detached(priority: .userInitiated) {
                    try await AppleVisionAnalyzer.analyzeOnDevice(
                        imageData: raw,
                        settings: settings,
                        context: promptContext
                    )
                }.value

            case .applePrivateCloud:
                outcome = try await Task.detached(priority: .userInitiated) {
                    try await AppleVisionAnalyzer.analyzePrivateCloud(
                        imageData: raw,
                        settings: settings,
                        context: promptContext
                    )
                }.value

            case .gemini:
                guard let credential = exec.geminiCredential else {
                    throw VisionError.providerUnavailable("Missing Gemini credentials.")
                }
                let prepared = await Task.detached(priority: .userInitiated) {
                    ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) ?? raw
                }.value
                let gemini = GeminiVision(
                    credential: credential,
                    model: settings.geminiModel,
                    settings: settings
                )
                outcome = try await gemini.analyze(imageData: prepared, context: promptContext)

            case .claude:
                let prepared = await Task.detached(priority: .userInitiated) {
                    ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) ?? raw
                }.value
                let vision = ClaudeVision(apiKey: exec.anthropicKey, settings: settings)
                outcome = try await vision.analyze(imageData: prepared, context: promptContext)

            case .localServer:
                let prepared = await Task.detached(priority: .userInitiated) {
                    ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) ?? raw
                }.value
                let local = LocalServerVision(
                    baseURL: settings.localServerURL,
                    model: settings.localServerModel,
                    settings: settings
                )
                outcome = try await local.analyze(imageData: prepared, context: promptContext)
            }

            return VisionResult(
                photo: photo,
                analysis: outcome.0,
                error: nil,
                model: modelID,
                inputTokens: outcome.1,
                outputTokens: outcome.2
            )
        } catch {
            return VisionResult(photo: photo, error: error.localizedDescription, model: modelID)
        }
    }

    @MainActor
    static func analyze(photo: Photo, model: AppModel) async -> VisionResult {
        let exec = await model.makeVisionExecutionContext()
        return await analyze(photo: photo, context: exec)
    }

    private static func describeContext(_ photo: Photo) -> String {
        var parts: [String] = []
        let trimmedTitle = photo.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty && !isCameraFilename(trimmedTitle) {
            parts.append("Current title: \(trimmedTitle)")
        }
        let trimmedDesc = photo.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDesc.isEmpty {
            let snippet = trimmedDesc.count > 240 ? String(trimmedDesc.prefix(240)) + "…" : trimmedDesc
            parts.append("Current description: \(snippet)")
        }
        if !photo.tags.isEmpty {
            parts.append("Current tags: \(photo.tags.joined(separator: ", "))")
        }
        if let taken = photo.formattedDateTaken {
            parts.append("Taken: \(taken)")
        }
        return parts.joined(separator: "\n")
    }

    /// Detects unedited camera/phone filenames (e.g. `IMG_4021`, `DSC01234`, `PXL_20260704_...`, `_MG_1234`)
    /// so we don't anchor the AI title generator on meaningless filenames.
    private static func isCameraFilename(_ raw: String) -> Bool {
        let base = raw.replacingOccurrences(of: #"\.[A-Za-z0-9]{2,5}$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = base.uppercased()
        let cameraPrefixes = ["IMG_", "IMG-", "DSC_", "DSC", "DSCF", "DSCN", "_DSC", "_MG_", "PXL_", "DJI_", "MVI_", "VID_", "GOPR", "GX0", "SAM_", "P10", "P11"]
        if cameraPrefixes.contains(where: { upper.hasPrefix($0) }),
           upper.contains(where: \.isNumber) {
            return true
        }
        // Pure timestamp/numeric filenames like 20260704_142301 or 1004231
        return upper.range(of: #"^[0-9_-]{6,}$"#, options: .regularExpression) != nil
    }
}

/// Cost estimates for Claude & Gemini, plus free/local labels for macOS & open-weight models.
enum VisionPricing {
    /// Approximate paid-tier USD per 1M input/output tokens (ordered from most specific to general for prefix matching).
    static let rates: [(prefix: String, input: Double, output: Double)] = [
        ("claude-opus-5", 5.0, 25.0),
        ("claude-sonnet-5", 3.0, 15.0),
        ("claude-haiku-5", 1.0, 5.0),
        ("claude-haiku-4-5", 1.0, 5.0),
        ("gemini-helium", 1.50, 7.50),
        ("gemini-3.5-flash-lite", 0.15, 0.60),
        ("gemini-3.8-flash", 0.30, 2.50),
        ("gemini-3-flash", 0.30, 2.50),
        ("gemini-3-pro", 1.25, 10.0),
        ("gemini-2.5-flash-lite", 0.10, 0.40),
        ("gemini-2.5-flash", 0.30, 2.50),
        ("gemini-2.5-pro", 1.25, 10.0),
    ]

    static func cost(model: String, input: Int, output: Int) -> Double {
        let lower = model.lowercased()
        let matched = rates.first(where: { lower == $0.prefix || lower.hasPrefix($0.prefix + "-") })
            ?? fallbackRate(for: lower)
        guard let rate = matched else { return 0 }
        return Double(input) / 1_000_000 * rate.input + Double(output) / 1_000_000 * rate.output
    }

    private static func fallbackRate(for lower: String) -> (prefix: String, input: Double, output: Double)? {
        guard lower.hasPrefix("gemini-") else { return nil }
        if lower.contains("helium") || lower.contains("hydrogen") {
            return ("gemini-helium", 1.50, 7.50)
        }
        if lower.contains("flash-lite") {
            return ("gemini-flash-lite", 0.15, 0.60)
        }
        if lower.contains("flash") {
            return ("gemini-flash", 0.30, 2.50)
        }
        if lower.contains("pro") {
            return ("gemini-pro", 1.25, 10.0)
        }
        return nil
    }

    static func estimate(model: String, input: Int, output: Int) -> String {
        if model == "apple-on-device" { return "Free · Apple On-Device" }
        if model == "apple-private-cloud" { return "Free · Apple Private Cloud" }
        if model.hasPrefix("local:") { return "Free · Local (\(model.dropFirst(6)))" }
        if model.lowercased().hasPrefix("gemma-") { return "Free tier · \(model)" }

        let value = cost(model: model, input: input, output: output)
        if value == 0 { return model }
        if value < 0.01 { return String(format: "~$%.4f", value) }
        return String(format: "~$%.2f", value)
    }

    /// Pre-flight batch cost estimate before starting an analysis run.
    static func preflightEstimate(count: Int, settings: VisionSettings) -> String {
        switch settings.provider {
        case .appleOnDevice:
            return "Free · Apple On-Device"
        case .applePrivateCloud:
            return "Free · Apple Private Cloud"
        case .localServer:
            let name = settings.localServerModel.isEmpty ? "Local" : settings.localServerModel
            return "Free · \(name)"
        case .gemini:
            guard count > 0 else { return "$0.00" }
            if settings.geminiModel.lowercased().hasPrefix("gemma-") {
                return "Free tier · \(settings.geminiModel)"
            }
            let outputPerPhoto: Int
            switch settings.geminiThinkingLevel {
            case .minimal: outputPerPhoto = 260
            case .low: outputPerPhoto = 450
            case .medium: outputPerPhoto = 900
            case .high, .auto: outputPerPhoto = 1400
            }
            let est = estimate(model: settings.geminiModel, input: count * 600, output: count * outputPerPhoto)
            if settings.geminiModel.contains("flash") || settings.geminiModel.lowercased().contains("helium") {
                return "\(est) (or free tier)"
            }
            return est
        case .claude:
            guard count > 0 else { return "$0.00" }
            let inputPerPhoto = 1600
            let outputPerPhoto: Int
            if settings.model.hasPrefix("claude-haiku") {
                outputPerPhoto = 400
            } else {
                switch settings.effort {
                case "low": outputPerPhoto = 500
                case "medium": outputPerPhoto = 950
                case "high": outputPerPhoto = 1800
                case "xhigh": outputPerPhoto = 3200
                case "max": outputPerPhoto = 5000
                default: outputPerPhoto = 950
                }
            }
            return estimate(
                model: settings.model,
                input: count * inputPerPhoto,
                output: count * outputPerPhoto
            )
        }
    }
}
