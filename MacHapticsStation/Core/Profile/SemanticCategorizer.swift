import Foundation

struct SemanticCategorizer {
    private static let rules: [(keyword: String, category: HapticCategory)] = {
        let rules = HapticCategory.allCases.flatMap { category in
            (ProfileDefaults.keywords[category] ?? []).map { ($0.lowercased(), category) }
        }
        // Swift's stable sort preserves category/default order for equally long matches.
        return rules.sorted { $0.0.count > $1.0.count }
    }()

    private var categories: [String: HapticCategory] = [:]
    private(set) var counts: [HapticCategory: Int] = [:]

    static func category(for name: String) -> HapticCategory {
        let key = normalized(name)
        return rules.first { key.contains($0.keyword) }?.category ?? .other
    }

    @discardableResult
    mutating func record(_ name: String) -> HapticCategory {
        let key = Self.normalized(name)
        if let category = categories[key] { return category }
        let category = Self.category(for: key)
        if !key.isEmpty {
            categories[key] = category
            counts[category, default: 0] += 1
        }
        return category
    }

    /// Keep full normalized names/paths as game-specific tokens. Splitting them
    /// into words would introduce broad rules such as "play" and "sfx".
    var categoryKeywords: [String: [String]] {
        var gameSpecific: [HapticCategory: [String]] = [:]
        for (name, category) in categories { gameSpecific[category, default: []].append(name) }
        return Dictionary(uniqueKeysWithValues: HapticCategory.allCases.map { category in
            let defaults = ProfileDefaults.keywords[category] ?? []
            let existing = Set(defaults)
            let names = (gameSpecific[category] ?? []).filter { !existing.contains($0) }.sorted()
            return (category.rawValue, defaults + names)
        })
    }

    private static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
