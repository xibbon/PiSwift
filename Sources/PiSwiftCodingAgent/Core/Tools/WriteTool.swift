import Foundation
import PiSwiftAI
import PiSwiftAgent

enum WriteToolError: LocalizedError, Sendable {
    case operationAborted
    case missingPath

    var errorDescription: String? {
        switch self {
        case .operationAborted:
            return "Operation aborted"
        case .missingPath:
            return "Missing path"
        }
    }
}

public func createWriteTool(cwd: String) -> AgentTool {
    createWriteTool(cwd: cwd, writeFile: writeMutationFile)
}

func writeMutationFile(_ path: String, _ content: String) throws {
    try content.write(toFile: path, atomically: true, encoding: .utf8)
}

func createWriteTool(
    cwd: String,
    writeFile: @escaping @Sendable (String, String) async throws -> Void
) -> AgentTool {
    var tool = AgentTool(
        label: "write",
        name: "write",
        description: "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
        parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable([
                "path": ["type": "string", "description": "Path to the file to write (relative or absolute)"],
                "content": ["type": "string", "description": "Content to write to the file"],
            ]),
            "required": AnyCodable(["path", "content"]),
        ]
    ) { _, params, signal, _ in
        if signal?.isCancelled == true {
            throw WriteToolError.operationAborted
        }
        guard let path = params["path"]?.value as? String else {
            throw WriteToolError.missingPath
        }
        let content = (params["content"]?.value as? String ?? "").replacingOccurrences(of: "\r\n", with: "\n")

        let absolutePath = resolveToCwd(path, cwd: cwd)

        return try await FileMutationQueue.shared.withFileLock(absolutePath) {
            guard signal?.isCancelled != true else { throw WriteToolError.operationAborted }
            let dir = URL(fileURLWithPath: absolutePath).deletingLastPathComponent().path
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard signal?.isCancelled != true else { throw WriteToolError.operationAborted }
            try await writeFile(absolutePath, content)
            guard signal?.isCancelled != true else { throw WriteToolError.operationAborted }

            return AgentToolResult(content: [.text(TextContent(text: "Successfully wrote to \(path)"))])
        }
    }
    tool.executeWithContext = { id, params, signal, onUpdate, context in
        try await createWriteTool(cwd: resolveToolExecutionCwd(context, fallback: cwd), writeFile: writeFile)
            .execute(id, params, signal, onUpdate)
    }
    tool.constrainedSampling = .jsonSchema(strict: .prefer)
    return tool
}
