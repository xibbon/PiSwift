import Foundation

struct NpmVersion: Comparable, Sendable {
    let core: [UInt64]
    let prerelease: [Substring]

    init?(_ value: String) {
        let withoutPrefix = value.hasPrefix("v") ? value.dropFirst() : value[...]
        let build = withoutPrefix.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard let version = build.first else { return nil }
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let coreText = parts.first else { return nil }
        let numbers = coreText.split(separator: ".", omittingEmptySubsequences: false)
        let core = numbers.compactMap(Self.parseNumber)
        guard numbers.count == 3, core.count == 3 else { return nil }
        let prerelease = parts.count == 2 ? Self.identifiers(parts[1]) : []
        guard let prerelease, prerelease.allSatisfy({
            !Self.isNumber($0) || $0 == "0" || !$0.hasPrefix("0")
        }) else { return nil }
        if build.count == 2, Self.identifiers(build[1]) == nil { return nil }
        self.init(core: core, prerelease: prerelease)
    }

    fileprivate init(core: [UInt64], prerelease: [Substring] = []) {
        self.core = core
        self.prerelease = prerelease
    }

    fileprivate static func parseNumber(_ value: Substring) -> UInt64? {
        guard isNumber(value), value == "0" || !value.hasPrefix("0"),
              let number = UInt64(value), number <= 9_007_199_254_740_991 else { return nil }
        return number
    }

    private static func isNumber(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func identifiers(_ value: Substring) -> [Substring]? {
        guard !value.isEmpty else { return nil }
        let identifiers = value.split(separator: ".", omittingEmptySubsequences: false)
        guard identifiers.allSatisfy({ !$0.isEmpty && $0.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
        } }) else { return nil }
        return identifiers
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
        if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty {
            return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty
        }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            let leftNumber = isNumber(left)
            let rightNumber = isNumber(right)
            if leftNumber != rightNumber { return leftNumber }
            if leftNumber, left.count != right.count { return left.count < right.count }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

func packageVersionIsNewer(_ target: String, than installed: String) -> Bool? {
    guard let target = NpmVersion(target), let installed = NpmVersion(installed) else { return nil }
    return target > installed
}

struct NpmVersionRange: Sendable {
    private enum Relation: String, CaseIterable, Sendable {
        case atMost = "<=", atLeast = ">=", less = "<", greater = ">", equal = "=", caret = "^", tildeAlias = "~>", tilde = "~"
    }

    private struct Comparator: Sendable {
        let relation: Relation
        let version: NpmVersion

        init(_ relation: Relation, _ version: NpmVersion) {
            self.relation = relation
            self.version = version
        }

        func matches(_ candidate: NpmVersion) -> Bool {
            switch relation {
            case .equal: candidate == version
            case .less: candidate < version
            case .greater: candidate > version
            case .atMost: candidate <= version
            case .atLeast: candidate >= version
            case .caret, .tilde, .tildeAlias: false
            }
        }
    }

    private struct PartialVersion {
        let version: NpmVersion
        let count: Int

        init?(_ value: Substring) {
            if let exact = NpmVersion(String(value)) {
                self.init(version: exact, count: 3)
                return
            }
            let text = value.hasPrefix("v") ? value.dropFirst() : value
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.count <= 3 else { return nil }
            var numbers: [UInt64] = []
            var foundWildcard = false
            for part in parts {
                if part == "*" || part == "x" || part == "X" {
                    foundWildcard = true
                } else if let number = NpmVersion.parseNumber(part) {
                    if !foundWildcard { numbers.append(number) }
                } else {
                    return nil
                }
            }
            self.init(version: NpmVersion(core: numbers + Array(repeating: 0, count: 3 - numbers.count)),
                      count: numbers.count)
        }

        private init(version: NpmVersion, count: Int) {
            self.version = version
            self.count = count
        }

        func next(at index: Int, prerelease: [Substring] = ["0"]) -> NpmVersion {
            var core = version.core
            core[index] += 1
            for reset in (index + 1)..<core.count { core[reset] = 0 }
            return NpmVersion(core: core, prerelease: prerelease)
        }
    }

    private let alternatives: [[Comparator]]

    init?(_ range: String) {
        var alternatives: [[Comparator]] = []
        for expression in range.components(separatedBy: "||") {
            guard let set = Self.comparatorSet(expression[...]) else { return nil }
            alternatives.append(set)
        }
        self.alternatives = alternatives
    }

    func matches(_ version: NpmVersion) -> Bool {
        alternatives.contains { comparators in
            comparators.allSatisfy { $0.matches(version) }
                && (version.prerelease.isEmpty || comparators.contains {
                    !$0.version.prerelease.isEmpty && $0.version.core == version.core
                })
        }
    }

    private static func comparatorSet(_ expression: Substring) -> [Comparator]? {
        let tokens = expression.split(whereSeparator: \.isWhitespace)
        if tokens.count == 3, tokens[1] == "-" {
            guard let lower = PartialVersion(tokens[0]), let upper = PartialVersion(tokens[2]) else { return nil }
            var comparators: [Comparator] = []
            if lower.count > 0 { comparators.append(Comparator(.atLeast, lower.version)) }
            if upper.count == 3 { comparators.append(Comparator(.atMost, upper.version)) }
            else if upper.count > 0 { comparators.append(Comparator(.less, upper.next(at: upper.count - 1))) }
            return comparators
        }

        var comparators: [Comparator] = []
        var remaining = tokens[...]
        while let token = remaining.popFirst() {
            let relation = Relation.allCases.first { token.hasPrefix($0.rawValue) }
            var operand = token.dropFirst(relation?.rawValue.count ?? 0)
            if operand.isEmpty, let next = remaining.popFirst() { operand = next }
            guard let partial = PartialVersion(operand) else { return nil }
            comparators += expand(relation ?? .equal, partial)
        }
        return comparators
    }

    private static func expand(_ relation: Relation, _ partial: PartialVersion) -> [Comparator] {
        let version = partial.version
        let count = partial.count
        if count == 0 {
            if relation == .less || relation == .greater {
                return [Comparator(.less, NpmVersion(core: [0, 0, 0], prerelease: ["0"]))]
            }
            return []
        }
        switch relation {
        case .caret:
            let index = version.core.prefix(count).firstIndex { $0 != 0 } ?? count - 1
            return [Comparator(.atLeast, version), Comparator(.less, partial.next(at: index))]
        case .tilde, .tildeAlias:
            return [Comparator(.atLeast, version), Comparator(.less, partial.next(at: min(count - 1, 1)))]
        default:
            if count == 3 { return [Comparator(relation, version)] }
        }
        switch relation {
        case .equal: return [Comparator(.atLeast, version), Comparator(.less, partial.next(at: count - 1))]
        case .greater: return [Comparator(.atLeast, partial.next(at: count - 1, prerelease: []))]
        case .atMost: return [Comparator(.less, partial.next(at: count - 1))]
        case .less: return [Comparator(.less, NpmVersion(core: version.core, prerelease: ["0"]))]
        case .atLeast: return [Comparator(.atLeast, version)]
        case .caret, .tilde, .tildeAlias: return []
        }
    }
}
