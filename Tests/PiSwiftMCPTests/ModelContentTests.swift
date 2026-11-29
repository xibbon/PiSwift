import Foundation
import PiSwiftAI
import PiSwiftMCP
import Testing

private actor ModelContentSaves {
    var values: [(Data, String)] = []

    func append(_ data: Data, extension fileExtension: String) {
        values.append((data, fileExtension))
    }
}

private enum ModelContentSaveError: LocalizedError {
    case diskFull

    var errorDescription: String? { "disk full" }
}

@Suite("toMcpModelContent")
struct ModelContentTests {
    private let link = McpContent(type: "resource_link", mimeType: "text/markdown",
        uri: "docs://guide", name: "guide", title: "The Guide",
        description: "How to use it", size: 2048)
    private let pdf = McpContent(type: "resource", resource:
        McpResourceContent(uri: "file:///r/report.pdf", blob: "JVBERg==", mimeType: "application/pdf"))

    private func text(_ block: ContentBlock) -> String? {
        if case .text(let value) = block { return value.text }
        return nil
    }

    @Test("names the read tool in resource links when there is one")
    func namesTheReadToolInResourceLinksWhenThereIsOne() async {
        let named = await toMcpModelContent(server: "docs", result: .init(content: [link]),
            options: .init(readResourceTool: "read_mcp_resource"))
        #expect(named.count == 1)
        #expect(named.first.flatMap(text) ==
            "[Resource docs://guide \"The Guide\" (text/markdown, 2.0KB): How to use it. Read it with read_mcp_resource (server \"docs\")]")

        let plain = await toMcpModelContent(server: "docs", result: .init(content: [
            .init(type: "resource_link", uri: "file:///a", name: "a")
        ]))
        #expect(plain.count == 1)
        #expect(plain.first.flatMap(text) == "[Resource file:///a \"a\"]")
    }

    @Test("saves binary resources, shows text blobs as text and keeps images")
    func savesBinaryResourcesShowsTextBlobsAsTextAndKeepsImages() async {
        let saved = ModelContentSaves()
        let json = Data(#"{"a":1}"#.utf8).base64EncodedString()
        let result = McpToolResult(content: [
            pdf,
            .init(type: "resource", resource: .init(uri: "docs://data", blob: json,
                mimeType: "application/json; charset=utf-8")),
            .init(type: "resource", resource: .init(uri: "docs://logo", blob: "AAAA", mimeType: "image/png")),
            .init(type: "resource", resource: .init(uri: "docs://raw", blob: "AAAA")),
        ])
        let converted = await toMcpModelContent(server: "docs", result: result,
            options: .init(saveOutput: { data, fileExtension in
                await saved.append(data, extension: fileExtension)
                return URL(fileURLWithPath: "/tmp/saved\(fileExtension)")
            }))
        #expect(converted.count == 4)
        #expect(text(converted[0]) == "[Binary resource file:///r/report.pdf (application/pdf, 4B) saved to /tmp/saved.pdf]")
        #expect(text(converted[1]) == #"{"a":1}"#)
        if case .image(let image) = converted[2] {
            #expect(image.data == "AAAA")
            #expect(image.mimeType == "image/png")
        } else { Issue.record("Expected image content") }
        #expect(text(converted[3]) == "[Binary resource docs://raw (unknown type, 3B) saved to /tmp/saved.bin]")
        let saves = await saved.values
        #expect(saves.count == 2)
        #expect(saves[0].0 == Data("%PDF".utf8))
        #expect(saves[0].1 == ".pdf")
        #expect(saves[1].0 == Data([0, 0, 0]))
        #expect(saves[1].1 == ".bin")
    }

    @Test("leaves binary resources out without a saver, and says why when saving fails")
    func leavesBinaryResourcesOutWithoutASaverAndSaysWhyWhenSavingFails() async {
        let unsaved = await toMcpModelContent(server: "docs", result: .init(content: [pdf]))
        #expect(unsaved.count == 1)
        #expect(unsaved.first.flatMap(text) == "[binary resource file:///r/report.pdf (application/pdf) omitted]")

        let failed = await toMcpModelContent(server: "docs", result: .init(content: [pdf]),
            options: .init(saveOutput: { _, _ in throw ModelContentSaveError.diskFull }))
        #expect(failed.count == 1)
        #expect(failed.first.flatMap(text) ==
            "[Binary resource file:///r/report.pdf (application/pdf, 4B) could not be saved: disk full]")
    }

    @Test("shows structured content as JSON when there are no content blocks")
    func showsStructuredContentAsJSONWhenThereAreNoContentBlocks() async {
        let converted = await toMcpModelContent(server: "docs",
            result: .init(content: [], structuredContent: AnyCodable([["id": 1]])))
        #expect(converted.count == 1)
        #expect(converted.first.flatMap(text) == "[\n  {\n    \"id\": 1\n  }\n]")
    }
}
