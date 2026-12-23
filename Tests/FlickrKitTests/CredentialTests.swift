import Foundation
import Testing
@testable import FlickrKit

/// Covers the record shape only — nothing here touches the real keychain.
@Suite("Stored credentials")
struct CredentialTests {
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
}
