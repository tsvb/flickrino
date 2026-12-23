import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class VisionMockProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VisionMockProtocol.self]
        config.httpAdditionalHeaders = ["X-Vision-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Vision-Mock"),
              let handler = Self.handlers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Gemini, Google OAuth, and Open-Weight Local Vision")
struct VisionProviderTests {
    @Test("GeminiVision sends x-goog-api-key or Bearer auth, decodes VisionAnalysis, and lists models")
    func geminiAnalyzeAndList() async throws {
        let seenHeaders = Mutex<(apiKey: String?, auth: String?)>((nil, nil))
        let session = VisionMockProtocol.makeSession { request in
            seenHeaders.withLock {
                $0 = (
                    request.value(forHTTPHeaderField: "x-goog-api-key"),
                    request.value(forHTTPHeaderField: "Authorization")
                )
            }
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr.contains("/models?pageSize=") {
                let body = #"{"models":[{"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]},{"name":"models/gemma-3-27b-it","supportedGenerationMethods":["generateContent"]},{"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]}]}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(body.utf8))
            }
            let body = #"{"candidates":[{"content":{"parts":[{"text":"{\"summary\":\"Boats in mist.\",\"suggestedTitle\":\"Misty Harbour\",\"suggestedTags\":[\"harbour\",\"mist\"],\"subjects\":[\"boats\"],\"quality\":\"Sharp\",\"notes\":\"\"}"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":512,"candidatesTokenCount":94}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        // 1. API Key path
        let apiClient = GeminiVision(credential: .apiKey("AIza-test"), model: "gemini-2.5-flash", session: session)
        let (analysis, inTok, outTok) = try await apiClient.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        #expect(analysis.suggestedTitle == "Misty Harbour")
        #expect(analysis.suggestedTags == ["harbour", "mist"])
        #expect(inTok == 512)
        #expect(outTok == 94)
        #expect(seenHeaders.withLock { $0.apiKey } == "AIza-test")

        // 2. Bearer OAuth path + model discovery filtering out non-generateContent models
        let models = try await GeminiVision.listModels(credential: .bearerToken("ya29.test"), session: session)
        #expect(models == ["gemini-2.5-flash", "gemma-3-27b-it"])
        #expect(seenHeaders.withLock { $0.auth } == "Bearer ya29.test")
    }

    @Test("GoogleOAuthService computes RFC 7636 PKCE S256 challenge and refreshes tokens")
    func googleOAuthPKCEAndRefresh() async throws {
        // RFC 7636 Appendix B test vector
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        #expect(GoogleOAuthService.pkceChallenge(for: verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")

        let session = VisionMockProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"access_token":"ya29.fresh","expires_in":3600,"token_type":"Bearer"}"#
            return (resp, Data(body.utf8))
        }
        let expired = GoogleOAuthToken(
            accessToken: "ya29.old",
            refreshToken: "1//refresh",
            expiresAt: Date().addingTimeInterval(-60),
            email: "tim@example.com"
        )
        let renewed = try await GoogleOAuthService.refresh(
            clientID: "cid.apps.googleusercontent.com",
            clientSecret: "",
            token: expired,
            session: session
        )
        #expect(renewed.accessToken == "ya29.fresh")
        #expect(renewed.refreshToken == "1//refresh")
        #expect(renewed.email == "tim@example.com")
        #expect(!renewed.isExpired)
    }

    @Test("LocalServerVision normalizes Ollama URLs, discovers via /api/tags, and retries without response_format on 400")
    func localServerGemma3AndFallbacks() async throws {
        #expect(LocalServerVision.normalizeBaseURL("http://127.0.0.1:11434") == "http://127.0.0.1:11434/v1")
        #expect(LocalServerVision.normalizeBaseURL("http://127.0.0.1:11434/v1/") == "http://127.0.0.1:11434/v1")

        let attempts = Mutex(0)
        let session = VisionMockProtocol.makeSession { request in
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr.hasSuffix("/v1/models") {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            if urlStr.hasSuffix("/api/tags") {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"models":[{"name":"gemma3:12b"},{"name":"qwen2.5vl:7b"}]}"#.utf8))
            }
            let n = attempts.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                // Simulate a local runner that rejects response_format: json_object
                let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"error":{"message":"response_format unsupported"}}"#.utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"choices":[{"message":{"content":"```json\n{\"summary\":\"Gemma 3 read.\",\"suggestedTitle\":\"Stone Bridge\",\"suggestedTags\":[\"bridge\"],\"subjects\":[\"bridge\"],\"quality\":\"Good\",\"notes\":\"\"}\n```"}}],"usage":{"prompt_tokens":300,"completion_tokens":60}}"#
            return (resp, Data(body.utf8))
        }

        let detected = try await LocalServerVision.listModels(baseURL: "http://127.0.0.1:11434", session: session)
        #expect(detected == ["gemma3:12b", "qwen2.5vl:7b"])

        let runner = LocalServerVision(baseURL: "http://127.0.0.1:11434", model: "gemma3:12b", session: session)
        let (analysis, _, _) = try await runner.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        #expect(analysis.suggestedTitle == "Stone Bridge")
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test("StoredCredentials decodes legacy records without Gemini fields and round-trips new ones")
    func storedCredentialsBackwardCompatibility() throws {
        let legacy = Data(#"{"apiKey":"k","apiSecret":"s","oauthToken":"","oauthSecret":"","userID":"","username":"","fullName":"","permission":"read","anthropicKey":"sk-ant"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(StoredCredentials.self, from: legacy)
        #expect(decodedLegacy.apiKey == "k")
        #expect(decodedLegacy.geminiKey == "")
        #expect(decodedLegacy.googleOAuthToken == nil)

        var updated = decodedLegacy
        updated.geminiKey = "AIza-123"
        updated.googleOAuthClientID = "client-id"
        updated.googleOAuthToken = GoogleOAuthToken(
            accessToken: "at", refreshToken: "rt", expiresAt: Date(timeIntervalSince1970: 2_000_000_000), email: "a@b.com"
        )
        let data = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(StoredCredentials.self, from: data)
        #expect(roundTripped == updated)
    }

    @Test("GeminiVision adapts payload for Gemma 3 models, ignores thought parts, and trims API key whitespace")
    func gemmaPayloadAndThoughtFiltering() async throws {
        let seenBody = Mutex<String>("")
        let seenKey = Mutex<String?>(nil)
        let session = VisionMockProtocol.makeSession { request in
            seenKey.withLock { $0 = request.value(forHTTPHeaderField: "x-goog-api-key") }
            if let bodyData = request.httpBody ?? request.httpBodyStream.map({ stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count > 0 { data.append(buffer, count: count) } else { break }
                }
                return data
            }) {
                seenBody.withLock { $0 = String(decoding: bodyData, as: UTF8.self) }
            }
            let body = #"{"candidates":[{"content":{"parts":[{"thought":true,"text":"Internal reasoning..."},{"text":"```json\n{\"summary\":\"Mountain ridge.\",\"suggestedTitle\":\"Alpine Ridge\",\"suggestedTags\":[\"mountains\"]}\n```"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":200,"candidatesTokenCount":40}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        let client = GeminiVision(credential: .apiKey("  AIza-trimmed \n"), model: "gemma-3-27b-it", session: session)
        let (analysis, inTok, outTok) = try await client.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        #expect(seenKey.withLock { $0 } == "AIza-trimmed")
        #expect(analysis.summary == "Mountain ridge.")
        #expect(analysis.suggestedTitle == "Alpine Ridge")
        #expect(analysis.suggestedTags == ["mountains"])
        #expect(analysis.subjects.isEmpty)
        #expect(inTok == 200)
        #expect(outTok == 40)

        let payloadStr = seenBody.withLock { $0 }
        #expect(!payloadStr.contains("systemInstruction"))
        #expect(!payloadStr.contains("responseSchema"))
        #expect(!payloadStr.contains("responseMimeType"))
    }

    @Test("GeminiVision fails fast on limit: 0 quota errors and parses RetryInfo retryDelay")
    func geminiQuotaHandlingAndTestModel() async throws {
        let attempts = Mutex(0)
        let zeroQuotaJSON = #"{"error":{"code":429,"message":"You exceeded your current quota, limit: 0 for model gemini-flash-latest.","status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"42s"}]}}"#

        let inspected = GeminiVision.inspectQuotaError(data: Data(zeroQuotaJSON.utf8))
        #expect(inspected.isZeroLimit)
        #expect(inspected.retryDelaySeconds == 42)

        let session = VisionMockProtocol.makeSession { request in
            attempts.withLock { $0 += 1 }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            return (resp, Data(zeroQuotaJSON.utf8))
        }

        let client = GeminiVision(credential: .apiKey("AIza-test"), model: "gemini-flash-latest", session: session)
        do {
            _ = try await client.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
            Issue.record("Expected 429 quota error")
        } catch let VisionError.api(status, message) {
            #expect(status == 429)
            #expect(message.contains("0 free-tier quota"))
            #expect(attempts.withLock { $0 } == 1)
        }

        let okSession = VisionMockProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"candidates":[{"content":{"parts":[{"text":"OK"}]},"finishReason":"STOP"}]}"#
            return (resp, Data(body.utf8))
        }
        let pingMsg = try await GeminiVision.testModel(credential: .apiKey("AIza-test"), model: "gemma-3-27b-it", session: okSession)
        #expect(pingMsg.contains("gemma-3-27b-it"))

        var creds = StoredCredentials()
        creds.geminiKey = "  AIza-key \n"
        #expect(CredentialStore.geminiKey(from: creds) == "AIza-key")
    }

    @Test("GeminiVision sends thinkingLevel for Helium, thinkingBudget for 2.5, omits disabled schema fields, and counts thoughtsTokenCount")
    func geminiThinkingConfigAndDynamicSchema() async throws {
        let capturedBodies = Mutex<[String]>([])
        let session = VisionMockProtocol.makeSession { request in
            if let bodyData = request.httpBody ?? request.httpBodyStream.map({ stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count > 0 { data.append(buffer, count: count) } else { break }
                }
                return data
            }) {
                capturedBodies.withLock { $0.append(String(decoding: bodyData, as: UTF8.self)) }
            }
            let body = #"{"candidates":[{"content":{"parts":[{"text":"{\"summary\":\"Red barn.\",\"subjects\":[\"barn\"]}"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":400,"candidatesTokenCount":50,"thoughtsTokenCount":120}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        // 1. Helium uses thinkingLevel and dynamic schema (disabled fields omitted)
        var settings = VisionSettings(
            provider: .gemini,
            geminiModel: "gemini-helium",
            geminiThinkingLevel: .low,
            describe: true,
            suggestTitle: false,
            suggestTags: false,
            assessQuality: false
        )
        let helium = GeminiVision(credential: .apiKey("AIza-test"), model: "gemini-helium", settings: settings, session: session)
        let (analysis, inTok, outTok) = try await helium.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        #expect(analysis.summary == "Red barn.")
        #expect(analysis.subjects == ["barn"])
        #expect(inTok == 400)
        #expect(outTok == 170) // 50 candidate + 120 thoughts

        let heliumBody = capturedBodies.withLock { $0[0] }
        #expect(heliumBody.contains("\"thinkingLevel\":\"low\""))
        #expect(!heliumBody.contains("thinkingBudget"))
        #expect(heliumBody.contains("\"summary\""))
        #expect(!heliumBody.contains("\"quality\""))
        #expect(!heliumBody.contains("\"suggestedTitle\""))

        // 2. Gemini 2.5 uses thinkingBudget instead of thinkingLevel
        settings.geminiModel = "gemini-2.5-flash"
        settings.geminiThinkingLevel = .minimal
        let flash25 = GeminiVision(credential: .apiKey("AIza-test"), model: "gemini-2.5-flash", settings: settings, session: session)
        _ = try await flash25.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        let flashBody = capturedBodies.withLock { $0[1] }
        #expect(flashBody.contains("\"thinkingBudget\":0"))
        #expect(!flashBody.contains("thinkingLevel"))

        // 3. Fallback retries without thinkingConfig when a model rejects it with 400
        let fallbackAttempts = Mutex(0)
        let fallbackSession = VisionMockProtocol.makeSession { request in
            let attempt = fallbackAttempts.withLock { v -> Int in v += 1; return v }
            if attempt == 1 {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"error":{"message":"thinkingConfig is not supported by this model"}}"#.utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"candidates":[{"content":{"parts":[{"text":"{\"subjects\":[\"tree\"]}"}]},"finishReason":"STOP"}]}"#
            return (resp, Data(body.utf8))
        }
        let fallbackClient = GeminiVision(credential: .apiKey("AIza-test"), model: "gemini-custom-test", settings: settings, session: fallbackSession)
        let (fallbackAnalysis, _, _) = try await fallbackClient.analyze(imageData: Data([0xFF, 0xD8, 0xFF]))
        #expect(fallbackAnalysis.subjects == ["tree"])
        #expect(fallbackAttempts.withLock { $0 } == 2)

        // 4. Backward-compatible VisionSettings decoding defaults geminiThinkingLevel to .low
        let legacySettingsData = Data(#"{"provider":"gemini","geminiModel":"gemini-helium"}"#.utf8)
        let decodedSettings = try JSONDecoder().decode(VisionSettings.self, from: legacySettingsData)
        #expect(decodedSettings.geminiThinkingLevel == .low)
        #expect(decodedSettings.activeSummaryLabel == "gemini-helium · low thinking")
    }
}
