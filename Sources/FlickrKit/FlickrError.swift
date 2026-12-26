import Foundation

public enum FlickrError: LocalizedError {
    case notConfigured
    case notAuthenticated
    case api(code: Int, message: String)
    case http(status: Int, body: String)
    case malformedResponse(String)
    case oauth(String)
    case permissionRequired(FlickrPermission)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Add your Flickr API key and secret in Settings first."
        case .notAuthenticated:
            return "Connect your Flickr account first."
        case let .api(code, message):
            return "Flickr error \(code): \(Self.sanitizedExcerpt(message))"
        case let .http(status, body):
            // Proxies and outages answer with a web page, which tells the reader nothing.
            let isWebPage = body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
            if status >= 500 || isWebPage {
                return "Flickr is having trouble (HTTP \(status)). Try again shortly."
            }
            return "HTTP \(status): \(Self.sanitizedExcerpt(body))"
        case let .malformedResponse(detail):
            return "Unexpected response from Flickr: \(Self.sanitizedExcerpt(detail))"
        case let .oauth(detail):
            return "Sign-in failed: \(Self.sanitizedExcerpt(detail))"
        case let .permissionRequired(permission):
            return "This needs '\(permission.label)' access. Reconnect your account with a wider scope in Settings."
        }
    }

    private static func sanitizedExcerpt(_ raw: String, limit: Int = 300) -> String {
        let redacted = HardenedSession.redactSensitiveText(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard redacted.count > limit else { return redacted }
        return String(redacted.prefix(limit)) + "…"
    }
}
