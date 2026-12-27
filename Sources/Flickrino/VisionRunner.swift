import FlickrKit
import Foundation

/// Immutable, `Sendable` snapshot of provider credentials and settings for off-main batch runs.
struct VisionExecutionContext: Sendable {
    var anthropicKey: String
    var geminiCredential: GeminiCredential?
    /// Why `geminiCredential` is missing, when signing in or refreshing failed.
    var geminiCredentialError: String? = nil
    var settings: VisionSettings
}

/// Shared plumbing for single and batch AI vision analysis across all providers
/// (Apple On-Device, Apple Private Cloud Compute, Google Gemini, Anthropic Claude, and Open-Weight Local).
enum VisionRunner {
    static let cancelledErrorMessage = "Canceled"

    static func consentMissingMessage(_ settings: VisionSettings) -> String {
        "You haven\u{2019}t allowed \(AppInfo.name) to send photos to \(settings.destinationLabel)."
    }

    static func isCancellationResult(_ result: VisionResult) -> Bool {
        result.analysis == nil && result.error == cancelledErrorMessage
    }

    static func analyze(photo: Photo, context exec: VisionExecutionContext) async -> VisionResult {
        let settings = exec.settings
        let modelID = settings.activeModelID

        if Task.isCancelled {
            return VisionResult(photo: photo, error: cancelledErrorMessage, model: modelID)
        }

        // Whatever started this, no photo leaves the Mac before the user agrees to who gets it.
        if settings.needsPhotoConsent {
            return VisionResult(photo: photo, error: consentMissingMessage(settings), model: modelID, stopsRun: true)
        }
        if settings.provider == .claude && exec.anthropicKey.isEmpty {
            return VisionResult(photo: photo, error: VisionError.noAPIKey.localizedDescription, model: modelID, stopsRun: true)
        }
        if settings.provider == .gemini && exec.geminiCredential == nil {
            return VisionResult(
                photo: photo,
                error: exec.geminiCredentialError
                    ?? "Configure a Gemini API key or Google Cloud OAuth sign-in in Settings → AI.",
                model: modelID,
                stopsRun: true
            )
        }

        // Large (1024px) is already under vision model resize thresholds, so this is the
        // fastest fetch that still preserves fine detail.
        guard photo.url(size: .large) ?? photo.url(size: .medium) != nil else {
            return VisionResult(photo: photo, error: "No downloadable size for this photo.", model: modelID)
        }

        let promptContext = describeContext(photo)

        do {
            try Task.checkCancellation()
            let raw = try await imageData(for: photo) { try await ImageStore.shared.data(for: $0) }
            try Task.checkCancellation()

            let outcome: (VisionAnalysis, Int, Int)

            switch settings.provider {
            case .appleOnDevice:
                outcome = try await AppleVisionAnalyzer.analyzeOnDevice(
                    imageData: raw,
                    settings: settings,
                    context: promptContext
                )

            case .applePrivateCloud:
                outcome = try await AppleVisionAnalyzer.analyzePrivateCloud(
                    imageData: raw,
                    settings: settings,
                    context: promptContext
                )

            case .gemini:
                guard let credential = exec.geminiCredential else {
                    throw VisionError.providerUnavailable("Missing Gemini credentials.")
                }
                guard let prepared = ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) else {
                    throw VisionError.imageUnreadable
                }
                try Task.checkCancellation()
                let gemini = GeminiVision(
                    credential: credential,
                    model: settings.geminiModel,
                    settings: settings
                )
                outcome = try await gemini.analyze(imageData: prepared, context: promptContext)

            case .claude:
                guard let prepared = ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) else {
                    throw VisionError.imageUnreadable
                }
                try Task.checkCancellation()
                let vision = ClaudeVision(apiKey: exec.anthropicKey, settings: settings)
                outcome = try await vision.analyze(imageData: prepared, context: promptContext)

            case .localServer:
                guard let prepared = ImagePreparer.jpegData(from: raw, maxDimension: settings.maxImageDimension) else {
                    throw VisionError.imageUnreadable
                }
                try Task.checkCancellation()
                let local = LocalServerVision(
                    baseURL: settings.localServerURL,
                    model: settings.localServerModel,
                    settings: settings
                )
                outcome = try await local.analyze(imageData: prepared, context: promptContext)
            }

            return VisionResult(
                photo: photo,
                analysis: outcome.0.sanitized(),
                error: nil,
                model: modelID,
                inputTokens: outcome.1,
                outputTokens: outcome.2
            )
        } catch is CancellationError {
            return VisionResult(photo: photo, error: cancelledErrorMessage, model: modelID)
        } catch let failure as BilledVisionFailure {
            return VisionResult(
                photo: photo,
                error: HardenedSession.redactSensitiveText(failure.localizedDescription),
                model: modelID,
                inputTokens: failure.inputTokens,
                outputTokens: failure.outputTokens,
                stopsRun: stopsRun(failure.error)
            )
        } catch {
            // A download that was interrupted by stopping isn't a failure.
            if Task.isCancelled { return VisionResult(photo: photo, error: cancelledErrorMessage, model: modelID) }
            let safeMessage = HardenedSession.redactSensitiveText(error.localizedDescription)
            return VisionResult(photo: photo, error: safeMessage, model: modelID, stopsRun: stopsRun(error))
        }
    }

    /// The best picture up to large. Flickr doesn't say which sizes a photo has right after an upload, and
    /// a small one lacks the larger sizes, so the next is tried when one can't be read.
    static func imageData(for photo: Photo, fetch: @Sendable (URL) async throws -> Data) async throws -> Data {
        var tried: Set<URL> = []
        for size in [PhotoSize.large, .medium, .small, .original] {
            guard let url = photo.url(size: size), tried.insert(url).inserted else { continue }
            do {
                return try await fetch(url)
            } catch VisionError.imageUnreadable {
                continue
            }
        }
        throw VisionError.imageUnreadable
    }

    /// Whether the next photo would fail the same way: a bad key, no credit, or nothing to connect to.
    static func stopsRun(_ error: Error) -> Bool {
        if let vision = error as? VisionError { return vision.stopsRun }
        guard let url = error as? URLError else { return false }
        switch url.code {
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .secureConnectionFailed, .serverCertificateUntrusted, .appTransportSecurityRequiresSecureConnection:
            return true
        default:
            return false
        }
    }

    @MainActor
    static func analyze(photo: Photo, model: AppModel) async -> VisionResult {
        let exec = await model.makeVisionExecutionContext(for: model.visionSettings)
        return await analyze(photo: photo, context: exec)
    }

    private static func describeContext(_ photo: Photo) -> String {
        var parts: [String] = []

        let trimmedTitle = sanitizeContextField(photo.title, maxLength: 120, singleLine: true)
        if !trimmedTitle.isEmpty && !isCameraFilename(trimmedTitle) {
            parts.append("Current title: \(trimmedTitle)")
        }

        let trimmedDesc = sanitizeContextField(photo.description, maxLength: 240, singleLine: false, appendEllipsis: true)
        if !trimmedDesc.isEmpty {
            parts.append("Current description: \(trimmedDesc)")
        }

        if !photo.tags.isEmpty {
            var cleanedTags: [String] = []
            cleanedTags.reserveCapacity(min(photo.tags.count, 25))
            var totalChars = 0
            for rawTag in photo.tags.prefix(25) {
                let tag = sanitizeContextField(rawTag, maxLength: 60, singleLine: true)
                guard !tag.isEmpty else { continue }
                let separatorCost = cleanedTags.isEmpty ? 0 : 2 // ", "
                if totalChars + separatorCost + tag.count > 300 {
                    if cleanedTags.isEmpty {
                        cleanedTags.append(String(tag.prefix(300)))
                    }
                    break
                }
                cleanedTags.append(tag)
                totalChars += separatorCost + tag.count
            }
            if !cleanedTags.isEmpty {
                parts.append("Current tags: \(cleanedTags.joined(separator: ", "))")
            }
        }

        if let rawTaken = photo.formattedDateTaken {
            let taken = sanitizeContextField(rawTaken, maxLength: 64, singleLine: true)
            if !taken.isEmpty {
                parts.append("Taken: \(taken)")
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func sanitizeContextField(
        _ raw: String,
        maxLength: Int,
        singleLine: Bool,
        appendEllipsis: Bool = false
    ) -> String {
        guard !raw.isEmpty else { return "" }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(normalized.unicodeScalars.count)
        for scalar in normalized.unicodeScalars {
            let v = scalar.value
            if scalar == "\n" || scalar == "\t" {
                scalars.append(singleLine ? " " : scalar)
                continue
            }
            // Strip ASCII C0 controls, DEL, C1 controls, and Unicode bidirectional override controls.
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v)
                || v == 0x200E || v == 0x200F || v == 0x061C {
                continue
            }
            scalars.append(scalar)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength else { return cleaned }
        if appendEllipsis, maxLength > 1 {
            return String(cleaned.prefix(maxLength - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects unedited camera/phone filenames (e.g. `IMG_4021`, `DSC01234`, `PXL_20260704_...`, `_MG_1234`)
    /// so we don't anchor the AI title generator on meaningless filenames.
    private static func isCameraFilename(_ raw: String) -> Bool {
        let base = raw.replacing(/\.[A-Za-z0-9]{2,5}$/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = base.uppercased()
        let cameraPrefixes = [
            "IMG_", "IMG-", "DSC_", "DSC", "DSCF", "DSCN", "_DSC", "_MG_",
            "PXL_", "DJI_", "MVI_", "VID_", "GOPR", "GX0", "SAM_", "P10", "P11",
        ]
        if cameraPrefixes.contains(where: { upper.hasPrefix($0) }),
           upper.contains(where: \.isNumber) {
            return true
        }
        // Pure timestamp/numeric filenames like 20260704_142301 or 1004231
        return upper.firstMatch(of: /^[0-9_-]{6,}$/) != nil
    }
}

/// Cost estimates for Claude & Gemini, plus free/local labels for macOS & open-weight models.
enum VisionPricing {
    /// Approximate paid-tier USD per 1M input/output tokens (ordered from most specific to general for prefix matching).
    static let rates: [(prefix: String, input: Double, output: Double)] = [
        ("claude-opus-5", 5.0, 25.0),
        ("claude-sonnet-5", 2.0, 10.0),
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

    /// Estimated cost of analyzing `count` photos, or 0 when the provider charges nothing.
    static func preflightCost(count: Int, settings: VisionSettings) -> Double {
        guard count > 0, let tokens = typicalTokens(settings) else { return 0 }
        return cost(model: settings.activeModelID, input: count * tokens.input, output: count * tokens.output)
    }

    /// Typical usage per photo for providers that bill by the token.
    private static func typicalTokens(_ settings: VisionSettings) -> (input: Int, output: Int)? {
        switch settings.provider {
        case .appleOnDevice, .applePrivateCloud, .localServer:
            return nil
        case .gemini:
            if settings.geminiModel.lowercased().hasPrefix("gemma-") { return nil }
            switch settings.geminiThinkingLevel {
            case .minimal: return (600, 260)
            case .low: return (600, 450)
            case .medium: return (600, 900)
            case .high, .auto: return (600, 1400)
            }
        case .claude:
            if settings.model.hasPrefix("claude-haiku") { return (1600, 400) }
            switch settings.effort {
            case "low": return (1600, 500)
            case "high": return (1600, 1800)
            case "xhigh": return (1600, 3200)
            case "max": return (1600, 5000)
            default: return (1600, 950)
            }
        }
    }

    /// Pre-flight batch cost estimate before starting an analysis run.
    static func preflightEstimate(count: Int, settings: VisionSettings) -> String {
        switch settings.provider {
        case .appleOnDevice:
            return "Free · Apple On-Device"
        case .applePrivateCloud:
            return "Free · Apple Private Cloud"
        case .localServer:
            if let host = settings.remoteServerHost { return "Cost depends on \(host)" }
            return "Free · \(settings.localServerModel.isEmpty ? "Local" : settings.localServerModel)"
        case .gemini, .claude:
            guard count > 0 else { return "$0.00" }
            let model = settings.activeModelID
            guard let tokens = typicalTokens(settings) else { return "Free tier · \(model)" }
            let est = estimate(model: model, input: count * tokens.input, output: count * tokens.output)
            let lower = model.lowercased()
            let mayBeFree = settings.provider == .gemini && (lower.contains("flash") || lower.contains("helium"))
            return mayBeFree ? "\(est) (or free tier)" : est
        }
    }
}
