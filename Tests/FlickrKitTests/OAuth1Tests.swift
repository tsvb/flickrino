import Testing
@testable import FlickrKit

/// Pinned vector cross-checked against an independent HMAC-SHA1 implementation
/// (Python's `hmac` + `urllib.parse`). The base string is asserted separately
/// because that is where encoding and ordering bugs actually surface — a wrong
/// signature alone tells you nothing about which stage broke.
@Suite("OAuth 1.0a signing")
struct OAuth1Tests {
    let params = [
        "status": "Hello Ladies + Additional Percents %",
        "include_entities": "true",
        "oauth_consumer_key": "xvz1evFS4wEEPTGEFPHBog",
        "oauth_nonce": "kYjzVBB8Y0ZFabxSWbWovY3uYSQ2pTgmZeNu2VS4cg",
        "oauth_signature_method": "HMAC-SHA1",
        "oauth_timestamp": "1318622958",
        "oauth_token": "370773112-GmHxMAgYyLbNEtIKZeRNFsMKPR9EyMZeS9weJAEb",
        "oauth_version": "1.0",
    ]
    let url = "https://api.twitter.com/1/statuses/update.json"
    let consumerSecret = "kAcSOqF21Fu85e7zjz7ZN2U4ZRhfV3WpwPAoE3Z7kBw"
    let tokenSecret = "LswwdoUaIvS8ltyTt5jkRh4J50vUPVVHtR2YPi5kE"

    @Test("builds the signature base string")
    func baseString() {
        let expected = "POST&https%3A%2F%2Fapi.twitter.com%2F1%2Fstatuses%2Fupdate.json"
            + "&include_entities%3Dtrue%26oauth_consumer_key%3Dxvz1evFS4wEEPTGEFPHBog"
            + "%26oauth_nonce%3DkYjzVBB8Y0ZFabxSWbWovY3uYSQ2pTgmZeNu2VS4cg"
            + "%26oauth_signature_method%3DHMAC-SHA1%26oauth_timestamp%3D1318622958"
            + "%26oauth_token%3D370773112-GmHxMAgYyLbNEtIKZeRNFsMKPR9EyMZeS9weJAEb"
            + "%26oauth_version%3D1.0"
            + "%26status%3DHello%2520Ladies%2520%252B%2520Additional%2520Percents%2520%2525"
        #expect(OAuth1.baseString(httpMethod: "POST", url: url, params: params) == expected)
    }

    @Test("produces the cross-verified signature")
    func referenceSignature() {
        let signature = OAuth1.signature(
            httpMethod: "POST",
            url: url,
            params: params,
            consumerSecret: consumerSecret,
            tokenSecret: tokenSecret
        )
        #expect(signature == "/LTOpTLdJVdsWvVIbN8GfTaHknA=")
    }

    @Test("normalizes the parameter string")
    func parameterString() {
        let expected = "include_entities=true&oauth_consumer_key=xvz1evFS4wEEPTGEFPHBog"
            + "&oauth_nonce=kYjzVBB8Y0ZFabxSWbWovY3uYSQ2pTgmZeNu2VS4cg"
            + "&oauth_signature_method=HMAC-SHA1&oauth_timestamp=1318622958"
            + "&oauth_token=370773112-GmHxMAgYyLbNEtIKZeRNFsMKPR9EyMZeS9weJAEb"
            + "&oauth_version=1.0&status=Hello%20Ladies%20%2B%20Additional%20Percents%20%25"
        #expect(OAuth1.query(from: params) == expected)
    }

    @Test("percent-encodes the reserved characters urlQueryAllowed would leave alone")
    func encoding() {
        #expect(OAuth1.percentEncode("a+b&c=d") == "a%2Bb%26c%3Dd")
        #expect(OAuth1.percentEncode("~-._") == "~-._")
        #expect(OAuth1.percentEncode("café") == "caf%C3%A9")
        #expect(OAuth1.percentEncode(" ") == "%20")
    }

    @Test("round-trips form-encoded replies including plus-as-space before percent decoding")
    func formParsing() {
        let parsed = OAuth1.parseFormEncoded("oauth_token=abc&oauth_token_secret=x%2Fy&user_nsid=12345%40N00&fullname=Jane+Doe%2BJr&empty=&=ignored")
        #expect(parsed["oauth_token"] == "abc")
        #expect(parsed["oauth_token_secret"] == "x/y")
        #expect(parsed["user_nsid"] == "12345@N00")
        #expect(parsed["fullname"] == "Jane Doe+Jr")
        #expect(parsed["empty"] == "")
        #expect(parsed[""] == nil)
    }

    @Test("formats deterministic RFC 5849 Authorization header containing only oauth_* params")
    func authorizationHeader() {
        var allParams = params
        allParams["oauth_signature"] = "/LTOpTLdJVdsWvVIbN8GfTaHknA="
        let header = OAuth1.authorizationHeader(params: allParams)

        let expected = "OAuth "
            + #"oauth_consumer_key="xvz1evFS4wEEPTGEFPHBog", "#
            + #"oauth_nonce="kYjzVBB8Y0ZFabxSWbWovY3uYSQ2pTgmZeNu2VS4cg", "#
            + #"oauth_signature="%2FLTOpTLdJVdsWvVIbN8GfTaHknA%3D", "#
            + #"oauth_signature_method="HMAC-SHA1", "#
            + #"oauth_timestamp="1318622958", "#
            + #"oauth_token="370773112-GmHxMAgYyLbNEtIKZeRNFsMKPR9EyMZeS9weJAEb", "#
            + #"oauth_version="1.0""#
        #expect(header == expected)
        #expect(!header.contains("status"))
        #expect(!header.contains("include_entities"))
    }
}
