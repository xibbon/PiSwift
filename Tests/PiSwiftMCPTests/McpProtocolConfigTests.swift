import Foundation
import PiSwiftMCP
import Testing

@Suite struct McpProtocolConfigTests {
    private struct HostEntry: Codable {
        let protocolMode: McpProtocolMode?
        let command: String?
        let url: String?
        let shared: Bool

        enum CodingKeys: String, CodingKey {
            case protocolMode = "protocol"
            case command, url, shared
        }
    }

    @Test(arguments: [nil, .auto, .stateless20260728] as [McpProtocolMode?])
    func protocolRoundTrip(mode: McpProtocolMode?) throws {
        for stdio in [true, false] {
            let entry = HostEntry(protocolMode: mode, command: stdio ? "x" : nil,
                                  url: stdio ? nil : "https://example.com/mcp", shared: true)
            let data = try JSONEncoder().encode(entry)
            let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let fields: [String: Any]
            switch validateMcpServerConfig(name: "s", value: raw) {
            case .stdio(let result):
                #expect(stdio)
                fields = result.fields
            case .http(let result):
                #expect(!stdio)
                fields = result.fields
            case .invalid(let message):
                Issue.record("Unexpected validation error: \(message)")
                return
            }
            #expect(fields.keys.contains("protocol") == (mode != nil))
            #expect(fields["protocol"] as? String == mode?.rawValue)
            #expect(fields["shared"] as? Bool == true)
            let saved = try JSONSerialization.data(withJSONObject: fields)
            let decoded = try JSONDecoder().decode(HostEntry.self, from: saved)
            #expect(decoded.protocolMode == mode)
            #expect(decoded.shared)
        }
    }

    @Test func invalidCommonFieldsFollowWireOrder() {
        func check(_ fields: [String: Any], _ suffix: String) {
            guard case .invalid(let message) = validateMcpServerConfig(name: "s", value: fields) else {
                Issue.record("Expected validation to fail")
                return
            }
            #expect(message == "server \"s\": " + suffix)
        }

        var fields: [String: Any] = [
            "enabled": 0, "protocol": NSNull(), "description": false, "timeout": 0, "command": "x",
        ]
        check(fields, "enabled must be a boolean")
        fields.removeValue(forKey: "enabled")
        let invalidModes: [Any] = [NSNull(), false, 3, [String](), [String: String](), "", "legacy", "AUTO", "2025-11-25"]
        for mode in invalidModes {
            fields["protocol"] = mode
            check(fields, "protocol must be \"auto\" or \"2026-07-28\"")
        }
        fields["protocol"] = "auto"
        check(fields, "description must be a string")
        fields.removeValue(forKey: "description")
        check(fields, "timeout must be a positive number of seconds")
    }
}
