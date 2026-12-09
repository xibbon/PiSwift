import CoreFoundation
import Foundation
import PiSwiftMCP

enum McpMetadataList: String, CaseIterable, Sendable {
    case tools, resources, prompts

    init?(notification: String) {
        guard let list = Self.allCases.first(where: { notification == "notifications/\($0.rawValue)/list_changed" }) else {
            return nil
        }
        self = list
    }

    var filterKey: WritableKeyPath<McpSubscriptionFilter, Bool?> {
        switch self {
        case .tools: \.toolsListChanged
        case .resources: \.resourcesListChanged
        case .prompts: \.promptsListChanged
        }
    }

    static func advertisedChanges(client: McpClient, definition: ServerEntry) async -> Set<Self> {
        let capabilities = await client.advertisedServerCapabilities()?.value as? [String: Any]
        return Set(allCases.filter { list in
            guard list != .resources || definition.exposeResources != false,
                  let fields = capabilities?[list.rawValue] as? [String: Any],
                  let flag = fields["listChanged"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
            return flag.boolValue
        })
    }
}

struct McpMetadataWatchClock: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    static let continuous: Self = {
        let start = ContinuousClock.now
        return Self(now: { start.duration(to: .now) }, sleep: { try await Task.sleep(for: $0) })
    }()
}

func watchMcpMetadata(
    _ lists: Set<McpMetadataList>, client: McpClient, clock: McpMetadataWatchClock,
    isCurrent: @Sendable () async -> Bool,
    refresh: @Sendable (Set<McpMetadataList>) async -> Void
) async {
    var filter = McpSubscriptionFilter()
    for list in lists { filter[keyPath: list.filterKey] = true }
    let delays: [Duration] = [.seconds(1), .seconds(5), .seconds(30)]
    var ends = 0
    while await client.isConnected(), await isCurrent(), !Task.isCancelled {
        let openedAt = clock.now()
        do {
            let subscription = try await client.listen(filter)
            let accepted = lists.filter { subscription.notifications[keyPath: $0.filterKey] == true }
            guard !accepted.isEmpty, await isCurrent(), !Task.isCancelled else {
                await subscription.close()
                return
            }
            if ends > 0 { await refresh(accepted) }
            _ = try? await subscription.closed
            await subscription.close()
        } catch {
            // An open failure and a closed stream use the same retry delay.
        }
        ends = clock.now() - openedAt > .seconds(30) ? 1 : ends + 1
        guard ends <= delays.count, await isCurrent(), !Task.isCancelled else { return }
        do { try await clock.sleep(delays[ends - 1]) } catch { return }
    }
}
