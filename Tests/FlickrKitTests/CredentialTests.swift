import Foundation
import Security
import Testing
@testable import FlickrKit

/// Covers the record shape only — nothing here touches the real keychain.
@Suite("Stored credentials")
struct CredentialTests {
    @Test("Trial builds keep their credentials apart from the installed app's")
    func keychainService() {
        #expect(Keychain.service(forBundleID: "com.flickrino.app") == "com.flickrino.credentials")
        #expect(Keychain.service(forBundleID: nil) == "com.flickrino.credentials")
        #expect(Keychain.service(forBundleID: "com.flickrino.app.sandbox") == "com.flickrino.app.sandbox.credentials")
    }

    @Test("The key that came with the app is used until someone enters their own, and never saved as theirs")
    func builtInKey() {
        let builtIn = FlickrAppCredentials(info: ["FlickrAPIKey": "shared", "FlickrAPISecret": "shared-secret"])
        #expect(builtIn == FlickrAppCredentials(key: "shared", secret: "shared-secret"))
        #expect(!FlickrAppCredentials(info: [:]).isFilled)

        var stored = StoredCredentials()
        #expect(stored.app(builtIn: builtIn) == builtIn)
        stored.setApp(builtIn, builtIn: builtIn)
        #expect(stored.apiKey.isEmpty && stored.apiSecret.isEmpty)

        let own = FlickrAppCredentials(key: "own", secret: "own-secret")
        stored.setApp(own, builtIn: builtIn)
        #expect(stored.app(builtIn: builtIn) == own)
        stored.setApp(builtIn, builtIn: builtIn)
        #expect(stored.app(builtIn: builtIn) == builtIn)
    }

    @Test("Only the key that everyone shares is paced")
    func sharedKeyPacing() {
        let builtIn = FlickrAppCredentials(key: "shared", secret: "shared-secret")
        let own = FlickrAppCredentials(key: "own", secret: "own-secret")
        let none = FlickrAppCredentials(key: "", secret: "")
        #expect(FlickrClient.pacer(for: builtIn, builtIn: builtIn) === FlickrClient.sharedKeyPacer)
        #expect(FlickrClient.pacer(for: own, builtIn: builtIn) == nil)
        #expect(FlickrClient.pacer(for: own, builtIn: none) == nil)
        #expect(FlickrClient.pacer(for: none, builtIn: none) == nil)

        let paced = FlickrClient(app: own, bulkPacer: CallPacer(interval: .seconds(4), burst: 100))
        #expect(paced.pacedDuration(forPhotos: 100) == nil)
        #expect(paced.pacedDuration(forPhotos: 1_000) == .seconds(3_600))
        #expect(FlickrClient(app: own).pacedDuration(forPhotos: 1_000) == nil)
    }

    @Test("The App Store version finds the sign-in that the download saved")
    func appStoreKeychainService() {
        #expect(Keychain.service(forBundleID: "com.shutterkeep.app") == Keychain.service(forBundleID: "com.flickrino.app"))
    }

    @Test("an empty record yields no usable token")
    func emptyRecord() {
        let stored = StoredCredentials()
        #expect(stored.token == nil)
        #expect(stored.app.isFilled == false)
    }

    @Test("a token needs all three of its parts before it counts")
    func partialToken() {
        var stored = StoredCredentials()
        stored.oauthToken = "abc"
        #expect(stored.token == nil, "secret and user id are still missing")

        stored.oauthSecret = "xyz"
        #expect(stored.token == nil, "user id is still missing")

        stored.userID = "12345@N00"
        #expect(stored.token?.token == "abc")
    }

    @Test("adopting and clearing a token round-trips")
    func adoptAndClear() {
        var stored = StoredCredentials()
        stored.adopt(
            token: FlickrAccessToken(
                token: "t", secret: "s", userID: "12345@N00",
                username: "tim", fullName: "Tim"
            ),
            permission: .delete
        )
        #expect(stored.permission == .delete)
        #expect(stored.token?.username == "tim")

        stored.clearToken()
        #expect(stored.token == nil)
        // Dropping the token must also drop the granted scope.
        #expect(stored.permission == .read)
    }

    @Test("clearing the token leaves the app credentials alone")
    func clearKeepsAppKeys() {
        var stored = StoredCredentials()
        stored.apiKey = "key"
        stored.apiSecret = "secret"
        stored.anthropicKey = "sk-ant-x"
        stored.clearToken()

        #expect(stored.app.isFilled)
        #expect(stored.anthropicKey == "sk-ant-x")
    }

    @Test("the whole record survives a JSON round trip")
    func codableRoundTrip() throws {
        var stored = StoredCredentials()
        stored.apiKey = "key"
        stored.apiSecret = "secret"
        stored.adopt(
            token: FlickrAccessToken(
                token: "t", secret: "s", userID: "1@N00", username: "tim", fullName: "Tim"
            ),
            permission: .write
        )
        stored.anthropicKey = "sk-ant-x"

        let data = try JSONEncoder().encode(stored)
        let decoded = try JSONDecoder().decode(StoredCredentials.self, from: data)
        #expect(decoded == stored)
    }

    @Test("a blank stored key falls back to the environment, and is not persisted")
    func anthropicFallback() {
        var stored = StoredCredentials()
        #expect(stored.anthropicKey.isEmpty)

        stored.anthropicKey = "sk-ant-explicit"
        #expect(CredentialStore.anthropicKey(from: stored) == "sk-ant-explicit")

        // `with` lets the UI preview an unsaved edit without mutating the record.
        #expect(CredentialStore.anthropicKey(from: stored.with(anthropicKey: "sk-ant-typed")) == "sk-ant-typed")
        #expect(stored.anthropicKey == "sk-ant-explicit")
    }

    @Test("empty or whitespace-only environment variables yield nil rather than empty string")
    func emptyEnvReturnsNil() {
        let empty = StoredCredentials()

        #expect(CredentialStore.anthropicKey(from: empty, environment: [:]) == nil)
        #expect(CredentialStore.anthropicKey(from: empty, environment: ["ANTHROPIC_API_KEY": ""]) == nil)
        #expect(CredentialStore.anthropicKey(from: empty, environment: ["ANTHROPIC_API_KEY": "   \n\t "]) == nil)
        #expect(CredentialStore.anthropicKey(from: empty, environment: ["ANTHROPIC_API_KEY": "  sk-ant-env  "]) == "sk-ant-env")

        #expect(CredentialStore.geminiKey(from: empty, environment: [:]) == nil)
        #expect(CredentialStore.geminiKey(from: empty, environment: ["GEMINI_API_KEY": ""]) == nil)
        #expect(CredentialStore.geminiKey(from: empty, environment: ["GEMINI_API_KEY": "  ", "GOOGLE_API_KEY": "\n"]) == nil)
        #expect(CredentialStore.geminiKey(from: empty, environment: ["GEMINI_API_KEY": "   ", "GOOGLE_API_KEY": " AIzaFallback "]) == "AIzaFallback")
        #expect(CredentialStore.geminiKey(from: empty, environment: ["GEMINI_API_KEY": "AIzaPrimary", "GOOGLE_API_KEY": "AIzaFallback"]) == "AIzaPrimary")
    }

    @Test("KeychainReadResult and CredentialLoadResult distinguish missing items from errors")
    func keychainAndLoadResultTypes() {
        let found: KeychainReadResult = .found("secret")
        let missing: KeychainReadResult = .notFound
        let denied: KeychainReadResult = .error(errSecAuthFailed)
        #expect(found != missing)
        #expect(denied == .error(errSecAuthFailed))

        let okResult = CredentialLoadResult(credentials: StoredCredentials(), loadError: nil)
        let errResult = CredentialLoadResult(credentials: StoredCredentials(), loadError: errSecUserCanceled)
        #expect(okResult.loadError == nil)
        #expect(errResult.loadError == errSecUserCanceled)
    }

    @Test("Spaces and line breaks pasted along with the API key are dropped, also when it is edited in place")
    func trimsPastedKeys() {
        var app = FlickrAppCredentials(key: " key\n", secret: "\tsecret ")
        #expect(app == FlickrAppCredentials(key: "key", secret: "secret"))
        app.key = "other\n"
        app.secret = " \n"
        #expect(app.key == "other")
        #expect(!app.isFilled)
    }
}
