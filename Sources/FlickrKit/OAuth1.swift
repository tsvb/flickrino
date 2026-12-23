import CryptoKit
import Foundation

/// OAuth 1.0a request signing, which is what Flickr still uses.
public enum OAuth1 {
    /// RFC 5849 unreserved character set — allocated once rather than per parameter.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// RFC 5849 percent encoding — stricter than `urlQueryAllowed`, which leaves
    /// `+`, `&`, and `=` intact and would corrupt the signature base string.
    public static func percentEncode(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: unreserved) ?? string
    }

    public static func query(from params: [String: String]) -> String {
        var encoded: [(name: String, value: String)] = []
        encoded.reserveCapacity(params.count)
        for (name, value) in params {
            encoded.append((percentEncode(name), percentEncode(value)))
        }
        encoded.sort { left, right in
            left.name == right.name ? left.value < right.value : left.name < right.name
        }
        return encoded.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
    }

    /// The string that actually gets signed. Exposed because almost every OAuth
    /// bug is an encoding or ordering mistake visible right here.
    public static func baseString(httpMethod: String, url: String, params: [String: String]) -> String {
        [
            httpMethod.uppercased(),
            percentEncode(url),
            percentEncode(query(from: params)),
        ].joined(separator: "&")
    }

    public static func signature(
        httpMethod: String,
        url: String,
        params: [String: String],
        consumerSecret: String,
        tokenSecret: String?
    ) -> String {
        let base = baseString(httpMethod: httpMethod, url: url, params: params)
        let signingKey = "\(percentEncode(consumerSecret))&\(percentEncode(tokenSecret ?? ""))"
        let code = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(base.utf8),
            using: SymmetricKey(data: Data(signingKey.utf8))
        )
        return Data(code).base64EncodedString()
    }

    /// Adds the `oauth_*` parameters and the resulting signature to `params`.
    public static func sign(
        httpMethod: String,
        url: String,
        params: [String: String],
        consumerKey: String,
        consumerSecret: String,
        token: String? = nil,
        tokenSecret: String? = nil
    ) -> [String: String] {
        var signed = params
        signed["oauth_consumer_key"] = consumerKey
        signed["oauth_nonce"] = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        signed["oauth_signature_method"] = "HMAC-SHA1"
        signed["oauth_timestamp"] = String(Int(Date().timeIntervalSince1970))
        signed["oauth_version"] = "1.0"
        if let token { signed["oauth_token"] = token }

        signed["oauth_signature"] = signature(
            httpMethod: httpMethod,
            url: url,
            params: signed,
            consumerSecret: consumerSecret,
            tokenSecret: tokenSecret
        )
        return signed
    }

    /// Formats `oauth_*` parameters into an RFC 5849 §3.5.1 `Authorization` header value.
    public static func authorizationHeader(params: [String: String]) -> String {
        let fields = params
            .filter { $0.key.hasPrefix("oauth_") }
            .sorted { $0.key < $1.key }
            .map { "\(percentEncode($0.key))=\"\(percentEncode($0.value))\"" }
            .joined(separator: ", ")
        return "OAuth \(fields)"
    }

    /// Parses `a=1&b=2` bodies, which is how the OAuth token endpoints reply.
    /// Decodes `+` as space before percent-decoding per `application/x-www-form-urlencoded`.
    public static func parseFormEncoded(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawName = parts.first, !rawName.isEmpty,
                  let name = rawName.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
                continue
            }
            if parts.count > 1 {
                let rawValue = parts[1].replacingOccurrences(of: "+", with: " ")
                result[name] = rawValue.removingPercentEncoding
            } else {
                result[name] = ""
            }
        }
        return result
    }
}
