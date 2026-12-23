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
            return "Flickr error \(code): \(message)"
        case let .http(status, body):
            return "HTTP \(status): \(body.prefix(300))"
        case let .malformedResponse(detail):
            return "Unexpected response from Flickr: \(detail)"
        case let .oauth(detail):
            return "Sign-in failed: \(detail)"
        case let .permissionRequired(permission):
            return "This needs '\(permission.label)' access. Reconnect your account with a wider scope in Settings."
        }
    }
}
