import Foundation
import Security

/// The API key + shared secret from https://www.flickr.com/services/apps/create/
public struct FlickrAppCredentials: Codable, Sendable, Equatable {
    // Pasting often brings along a space or line break, which would make every signature wrong.
    public var key: String {
        didSet { key = Self.trimmed(key) }
    }
    public var secret: String {
        didSet { secret = Self.trimmed(secret) }
    }

    public init(key: String, secret: String) {
        self.key = Self.trimmed(key)
        self.secret = Self.trimmed(secret)
    }

    /// The key that came with this build, which everyone who uses it shares. Empty unless the build was
    /// given one; see APP_STORE.md. It can be read out of the app, so it only names the app to Flickr:
    /// getting at an account still takes that person's sign-in.
    public static let builtIn = FlickrAppCredentials(info: Bundle.main.infoDictionary ?? [:])

    init(info: [String: Any]) {
        self.init(key: info["FlickrAPIKey"] as? String ?? "", secret: info["FlickrAPISecret"] as? String ?? "")
    }

    public var isFilled: Bool { !key.isEmpty && !secret.isEmpty }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The long-lived access token handed back at the end of the OAuth dance.
public struct FlickrAccessToken: Codable, Sendable, Equatable {
    public var token: String
    public var secret: String
    public var userID: String
    public var username: String
    public var fullName: String

    public init(token: String, secret: String, userID: String, username: String, fullName: String) {
        self.token = token
        self.secret = secret
        self.userID = userID
        self.username = username
        self.fullName = fullName
    }
}

/// What the access token is allowed to do. Flickr's scopes are cumulative.
public enum FlickrPermission: String, Codable, Sendable, CaseIterable {
    case read
    case write
    case delete

    public var label: String {
        switch self {
        case .read: return "Read only"
        case .write: return "Read and write"
        case .delete: return "Read, write, and delete"
        }
    }
}

/// OAuth 2.0 session for Google Cloud / Gemini Developer API access.
public struct GoogleOAuthToken: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var email: String

    public init(accessToken: String, refreshToken: String, expiresAt: Date, email: String = "") {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.email = email
    }

    public var isExpired: Bool {
        Date().addingTimeInterval(60) >= expiresAt
    }
}

/// Everything the app persists, as one record.
///
/// This is deliberately a single blob: each keychain item carries its own ACL,
/// and macOS prompts per item. Consolidating everything here means one authorization
/// prompt total, even as additional AI providers are added.
public struct StoredCredentials: Codable, Sendable, Equatable {
    public var apiKey = ""
    public var apiSecret = ""
    public var oauthToken = ""
    public var oauthSecret = ""
    public var userID = ""
    public var username = ""
    public var fullName = ""
    public var permission = FlickrPermission.read
    /// Blank means "fall back to ANTHROPIC_API_KEY"; we never persist the env value.
    public var anthropicKey = ""
    /// Blank means "fall back to GEMINI_API_KEY"; we never persist the env value.
    public var geminiKey = ""
    /// Optional Google Cloud OAuth Desktop client for OAuth-based Gemini API calls.
    public var googleOAuthClientID = ""
    public var googleOAuthClientSecret = ""
    public var googleOAuthToken: GoogleOAuthToken?

    public init() {}

    /// Backward-compatible decoding so existing Keychain blobs without Gemini/Google fields load cleanly.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        apiSecret = try c.decodeIfPresent(String.self, forKey: .apiSecret) ?? ""
        oauthToken = try c.decodeIfPresent(String.self, forKey: .oauthToken) ?? ""
        oauthSecret = try c.decodeIfPresent(String.self, forKey: .oauthSecret) ?? ""
        userID = try c.decodeIfPresent(String.self, forKey: .userID) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        fullName = try c.decodeIfPresent(String.self, forKey: .fullName) ?? ""
        permission = try c.decodeIfPresent(FlickrPermission.self, forKey: .permission) ?? .read
        anthropicKey = try c.decodeIfPresent(String.self, forKey: .anthropicKey) ?? ""
        geminiKey = try c.decodeIfPresent(String.self, forKey: .geminiKey) ?? ""
        googleOAuthClientID = try c.decodeIfPresent(String.self, forKey: .googleOAuthClientID) ?? ""
        googleOAuthClientSecret = try c.decodeIfPresent(String.self, forKey: .googleOAuthClientSecret) ?? ""
        googleOAuthToken = try c.decodeIfPresent(GoogleOAuthToken.self, forKey: .googleOAuthToken)
    }

    public var app: FlickrAppCredentials {
        FlickrAppCredentials(key: apiKey, secret: apiSecret)
    }

    /// The person's own key if they entered one, and otherwise the one that came with the app.
    public func app(builtIn: FlickrAppCredentials) -> FlickrAppCredentials {
        app.isFilled ? app : builtIn
    }

    /// Keeps only a key that the person entered, so that a later version can bring a new built-in one.
    public mutating func setApp(_ app: FlickrAppCredentials, builtIn: FlickrAppCredentials) {
        apiKey = app == builtIn ? "" : app.key
        apiSecret = app == builtIn ? "" : app.secret
    }

    public var token: FlickrAccessToken? {
        guard !oauthToken.isEmpty, !oauthSecret.isEmpty, !userID.isEmpty else { return nil }
        return FlickrAccessToken(
            token: oauthToken,
            secret: oauthSecret,
            userID: userID,
            username: username,
            fullName: fullName
        )
    }

    public mutating func adopt(token: FlickrAccessToken, permission: FlickrPermission) {
        oauthToken = token.token
        oauthSecret = token.secret
        userID = token.userID
        username = token.username
        fullName = token.fullName
        self.permission = permission
    }

    public func with(anthropicKey: String) -> StoredCredentials {
        var copy = self
        copy.anthropicKey = anthropicKey
        return copy
    }

    public func with(geminiKey: String) -> StoredCredentials {
        var copy = self
        copy.geminiKey = geminiKey
        return copy
    }

    public mutating func clearToken() {
        oauthToken = ""
        oauthSecret = ""
        userID = ""
        username = ""
        fullName = ""
        permission = .read
    }
}

/// Outcome of loading stored credentials, carrying any Keychain error so callers
/// can avoid overwriting existing secrets after a denied or failed Keychain read.
public struct CredentialLoadResult: Sendable, Equatable {
    public var credentials: StoredCredentials
    public var loadError: OSStatus?

    public init(credentials: StoredCredentials, loadError: OSStatus? = nil) {
        self.credentials = credentials
        self.loadError = loadError
    }
}

/// Reads and writes the single keychain record.
public enum CredentialStore {
    private static let account = "flickrino.credentials.v1"
    private static let migrationFlag = "flickrino.migratedCredentials"

    /// The five items this used to be, kept only long enough to migrate.
    private enum Legacy {
        static let apiKey = "flickr.api.key"
        static let apiSecret = "flickr.api.secret"
        static let oauthToken = "flickr.oauth.token"
        static let oauthSecret = "flickr.oauth.secret"
        static let anthropicKey = "anthropic.api.key"
        static let all = [apiKey, apiSecret, oauthToken, oauthSecret, anthropicKey]

        static let userID = "flickr.user.id"
        static let username = "flickr.user.name"
        static let fullName = "flickr.user.fullname"
        static let permission = "flickr.permission"
        static let defaultsKeys = [userID, username, fullName, permission]
    }

    /// One keychain read per launch. Distinguishes `.notFound` (which triggers
    /// one-time legacy migration) from Keychain read/decode errors (which never
    /// run migration and surface `loadError` so callers do not clobber stored secrets).
    public static func loadChecked() -> CredentialLoadResult {
        switch Keychain.read(account) {
        case let .found(raw):
            guard let data = raw.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(StoredCredentials.self, from: data) else {
                return CredentialLoadResult(credentials: StoredCredentials(), loadError: errSecDecode)
            }
            return CredentialLoadResult(credentials: decoded, loadError: nil)
        case .notFound:
            return migrateFromLegacyLayout()
        case let .error(status):
            return CredentialLoadResult(credentials: StoredCredentials(), loadError: status)
        }
    }

    /// One keychain read per launch. Falls back to migrating the old layout the
    /// first time, then never touches those items again.
    public static func load() -> StoredCredentials {
        loadChecked().credentials
    }

    public static func save(_ credentials: StoredCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        try Keychain.set(String(decoding: data, as: UTF8.self), for: account)
    }

    public static func anthropicKey(from stored: StoredCredentials) -> String? {
        anthropicKey(from: stored, environment: ProcessInfo.processInfo.environment)
    }

    static func anthropicKey(from stored: StoredCredentials, environment: [String: String]) -> String? {
        let trimmed = stored.anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        guard let env = environment["ANTHROPIC_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !env.isEmpty else {
            return nil
        }
        return env
    }

    public static func geminiKey(from stored: StoredCredentials) -> String? {
        geminiKey(from: stored, environment: ProcessInfo.processInfo.environment)
    }

    static func geminiKey(from stored: StoredCredentials, environment: [String: String]) -> String? {
        let trimmed = stored.geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let env = environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        if let env = environment["GOOGLE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return nil
    }

    /// Reads the pre-consolidation items once, rewrites them as one record, and
    /// deletes the originals ONLY after saving the consolidated record succeeds.
    private static func migrateFromLegacyLayout() -> CredentialLoadResult {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migrationFlag) else {
            return CredentialLoadResult(credentials: StoredCredentials(), loadError: nil)
        }

        func readLegacy(_ key: String) -> (String?, OSStatus?) {
            switch Keychain.read(key) {
            case let .found(value): return (value, nil)
            case .notFound: return (nil, nil)
            case let .error(status): return (nil, status)
            }
        }

        let apiKeyRead = readLegacy(Legacy.apiKey)
        let apiSecretRead = readLegacy(Legacy.apiSecret)
        let oauthTokenRead = readLegacy(Legacy.oauthToken)
        let oauthSecretRead = readLegacy(Legacy.oauthSecret)
        let anthropicKeyRead = readLegacy(Legacy.anthropicKey)

        if let readError = [
            apiKeyRead.1,
            apiSecretRead.1,
            oauthTokenRead.1,
            oauthSecretRead.1,
            anthropicKeyRead.1,
        ].compactMap({ $0 }).first {
            return CredentialLoadResult(credentials: StoredCredentials(), loadError: readError)
        }

        var credentials = StoredCredentials()
        credentials.apiKey = apiKeyRead.0 ?? ""
        credentials.apiSecret = apiSecretRead.0 ?? ""
        credentials.oauthToken = oauthTokenRead.0 ?? ""
        credentials.oauthSecret = oauthSecretRead.0 ?? ""
        credentials.anthropicKey = anthropicKeyRead.0 ?? ""
        credentials.userID = defaults.string(forKey: Legacy.userID) ?? ""
        credentials.username = defaults.string(forKey: Legacy.username) ?? ""
        credentials.fullName = defaults.string(forKey: Legacy.fullName) ?? ""
        credentials.permission = defaults.string(forKey: Legacy.permission)
            .flatMap(FlickrPermission.init(rawValue:)) ?? .read

        guard credentials != StoredCredentials() else {
            defaults.set(true, forKey: migrationFlag)
            return CredentialLoadResult(credentials: credentials, loadError: nil)
        }

        do {
            try save(credentials)
        } catch let error as KeychainError {
            return CredentialLoadResult(credentials: credentials, loadError: error.status)
        } catch {
            return CredentialLoadResult(credentials: credentials, loadError: errSecIO)
        }

        defaults.set(true, forKey: migrationFlag)
        Legacy.all.forEach(Keychain.delete)
        Legacy.defaultsKeys.forEach(defaults.removeObject(forKey:))
        return CredentialLoadResult(credentials: credentials, loadError: nil)
    }

    /// Forgets everything, including the migration marker.
    public static func reset() {
        Keychain.delete(account)
        UserDefaults.standard.removeObject(forKey: migrationFlag)
    }
}
