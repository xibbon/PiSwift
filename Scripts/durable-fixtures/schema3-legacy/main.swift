import Foundation
import PiSwiftChord
import PiSwiftDurable

let arguments = Array(CommandLine.arguments.dropFirst())
let prefix = arguments[2].isEmpty ? nil : arguments[2]
if arguments[0] == "refuse" {
    do {
        let storage = try await SqliteStorage.open(path: arguments[1], prefix: prefix)
        try await storage.close(context: .background)
        throw SessionError.message("The v1.7 Swift reader accepted schema 3")
    } catch {
        guard String(describing: error) == "Durable SQLite schema version 3 is newer than supported version 2" else {
            throw error
        }
    }
} else {
    let input = try Data(contentsOf: URL(fileURLWithPath: arguments[3]))
    let writes = try JSONValue(jsonData: input).decode([StorageWrite].self)
    let storage = try await SqliteStorage.open(path: arguments[1], prefix: prefix)
    let result = try await storage.commit([writes], receive: { _, _ in }, context: .background)
    if case .refused(_, let error) = result { throw error }
    try await storage.close(context: .background)
}
