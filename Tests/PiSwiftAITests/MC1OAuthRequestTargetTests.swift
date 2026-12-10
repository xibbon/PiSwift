import Foundation
import Testing
@testable import PiSwiftAI

#if canImport(Network)
@Suite("MCP OAuth request targets")
struct MC1OAuthRequestTargetTests {
    private let redirectURI = "http://127.0.0.1/oauth/callback"

    @Test(arguments: [
        "", "http://[", "/callback\u{0}", "/a\tb", "http://", "http://[foo]/",
        "http://other.example:65536/callback", "//other.example:bad/callback",
        "//other.example:99999999999999999999999999/callback",
    ])
    func rejectsMalformedTargets(_ target: String) {
        #expect(URLComponents(oauthRequestTarget: target[...], redirectURI: redirectURI) == nil)
    }

    @Test(arguments: ["/oauth/callback", "callback", "https://other.example/oauth/callback", "http://[::1]/oauth/callback"])
    func keepsRegisteredOrigin(_ path: String) throws {
        let query = "?code=first%2Bsecond&state=s1"
        let target = path + query
        let result = try #require(URLComponents(oauthRequestTarget: target[...], redirectURI: redirectURI))
        #expect(result.url?.absoluteString == redirectURI + query)
    }
}
#endif
