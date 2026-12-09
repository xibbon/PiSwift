import Darwin
import Foundation

/// Compile all alternatives once for both forms of each model path.
struct ModelScopeGlob {
    static let maximumAlternatives = 100_000
    private let alternatives: [[String]]

    struct LimitError: LocalizedError {
        let limit: Int
        var errorDescription: String? { "Model scope exceeds the limit of \(limit) brace alternatives." }
    }

    init(_ pattern: String, alternativeLimit: Int = maximumAlternatives) throws(LimitError) {
        let limit = min(alternativeLimit, Self.maximumAlternatives)
        guard limit > 0, scopeAlternativeCount(pattern, limit: limit) <= limit else {
            throw LimitError(limit: limit)
        }
        var pending = [pattern]
        var alternatives: [[String]] = []
        while let next = pending.popLast() {
            if let expanded = expandScopeBraces(next) {
                pending.append(contentsOf: expanded.reversed())
            } else {
                alternatives.append(next.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
            }
        }
        self.alternatives = alternatives
    }

    func matches(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return alternatives.contains { matchesScopePath(parts, $0) }
    }
}

private func matchesScopePath(_ pathParts: [String], _ patternParts: [String]) -> Bool {
    func match(_ pathIndex: Int, _ patternIndex: Int) -> Bool {
        guard patternIndex < patternParts.count else { return pathIndex == pathParts.count }
        let part = patternParts[patternIndex]
        if part == "**" {
            if match(pathIndex, patternIndex + 1) { return true }
            var index = pathIndex
            while index < pathParts.count, !pathParts[index].hasPrefix(".") {
                index += 1
                if match(index, patternIndex + 1) { return true }
            }
            return false
        }
        guard pathIndex < pathParts.count else { return false }
        let matches = part.withCString { patternPointer in
            pathParts[pathIndex].withCString { pathPointer in
                fnmatch(patternPointer, pathPointer, FNM_CASEFOLD | FNM_PERIOD) == 0
            }
        }
        return matches && match(pathIndex + 1, patternIndex + 1)
    }
    return match(0, 0)
}

/// Add the branch counts inside each group. Multiply the counts of adjacent groups.
private func scopeAlternativeCount(_ pattern: String, limit: Int) -> Int {
    struct Group {
        var completedBranches: Int64 = 0
        var currentBranch: Int64 = 1
    }
    // Keep one excess result. The product of two capped counts fits in Int64.
    let cap = Int64(limit) + 1
    var group = Group()
    var parents: [Group] = []
    var escaped = false
    for character in pattern {
        if escaped {
            escaped = false
            continue
        }
        switch character {
        case "\\": escaped = true
        case "{":
            parents.append(group)
            group = Group()
        case "," where !parents.isEmpty:
            group.completedBranches = min(cap, group.completedBranches + group.currentBranch)
            group.currentBranch = 1
        case "}" where !parents.isEmpty:
            let count = group.completedBranches == 0 ? 1 : min(cap, group.completedBranches + group.currentBranch)
            group = parents.removeLast()
            group.currentBranch = min(cap, group.currentBranch * count)
        default: break
        }
    }
    // An unmatched opening brace makes its remaining text literal.
    return Int((parents.first ?? group).currentBranch)
}

private func expandScopeBraces(_ pattern: String) -> [String]? {
    var depth = 0
    var start: String.Index?
    var separators: [String.Index] = []
    var escaped = false
    for index in pattern.indices {
        let character = pattern[index]
        if escaped {
            escaped = false
            continue
        }
        if character == "\\" {
            escaped = true
            continue
        }
        if character == "{" {
            if depth == 0 { start = index }
            depth += 1
        } else if character == ",", depth == 1 {
            separators.append(index)
        } else if character == "}", depth > 0 {
            depth -= 1
            if depth == 0, let start, !separators.isEmpty {
                let prefix = String(pattern[..<start])
                let suffix = String(pattern[pattern.index(after: index)...])
                var partStart = pattern.index(after: start)
                return (separators + [index]).map { end in
                    defer { partStart = pattern.index(after: end) }
                    return prefix + pattern[partStart..<end] + suffix
                }
            }
        }
    }
    return nil
}
