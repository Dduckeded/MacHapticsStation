import Foundation

// MARK: - Enhanced engine (强化引擎) preferences store
//
// Persists the user's enhanced-engine options next to the other app state
// (~/Library/Application Support/MacHapticsStation/enhanced-engine.json) and
// owns the two derived values the offline analyzer needs:
//
//   * the static preset behind `presetName` (balanced / aggressive / precise / fast)
//   * the keyword table = ProfileDefaults.keywords overlaid with the user's
//     `customKeywords`, so analysis can use user rules without touching
//     Core/Profile/SemanticCategorizer.

final class EnhancedEngineStore {
    /// All built-in presets, in the order shown in the settings page.
    static let presets: [EnhancedEnginePreferences] = [.balanced, .aggressive, .precise, .fast]

    private let fileURL: URL
    private let fileManager: FileManager

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.fileURL = fileURL ?? Self.defaultFileURL(fileManager: fileManager)
    }

    /// `~/Library/Application Support/MacHapticsStation/enhanced-engine.json`.
    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("MacHapticsStation", isDirectory: true)
            .appendingPathComponent("enhanced-engine.json", isDirectory: false)
    }

    /// Location of the backing JSON file (also handy for diagnostics).
    var storageURL: URL { fileURL }

    // MARK: - Persistence

    /// Loads the stored preferences. A missing, unreadable or corrupt file
    /// yields the `.balanced` preset so the settings page is always usable.
    func load() -> EnhancedEnginePreferences {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(EnhancedEnginePreferences.self, from: data) else {
            return .balanced
        }
        return Self.normalized(stored)
    }

    /// Atomically writes the preferences. Returns false when the file could not
    /// be written (read-only home, full disk, …); callers may keep the value
    /// in memory and retry later.
    @discardableResult
    func save(_ preferences: EnhancedEnginePreferences) -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Self.normalized(preferences)) else { return false }
        do {
            // `.atomic` writes a sibling temp file and renames it into place,
            // so a crash never leaves a half-written JSON file behind.
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Presets

    /// Resolves `presetName` to one of the four static presets.
    /// Unknown or empty names fall back to `.balanced`.
    static func preset(named name: String) -> EnhancedEnginePreferences {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "balanced": return .balanced
        case "aggressive": return .aggressive
        case "precise": return .precise
        case "fast": return .fast
        default: return .balanced
        }
    }

    /// True when `name` is one of the four built-in presets.
    static func isPresetName(_ name: String) -> Bool {
        presetNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static let presetNames = Set(presets.map(\.presetName))

    /// Applies the named preset while keeping the user's custom keywords, so
    /// switching presets never throws away hand-written rules.
    func applyPreset(named name: String, to current: EnhancedEnginePreferences) -> EnhancedEnginePreferences {
        var next = Self.preset(named: name)
        next.customKeywords = Self.sanitizedKeywords(current.customKeywords)
        return next
    }

    // MARK: - Keywords

    /// `ProfileDefaults.keywords` with the user's custom keywords appended per
    /// category (trimmed, de-duplicated case-insensitively, unknown categories
    /// and empty strings dropped).
    static func mergedKeywords(_ custom: [String: [String]]) -> [HapticCategory: [String]] {
        let extra = sanitizedKeywords(custom)
        var merged: [HapticCategory: [String]] = [:]
        for category in HapticCategory.allCases {
            var keywords: [String] = []
            var seen: Set<String> = []
            for keyword in (ProfileDefaults.keywords[category] ?? []) + (extra[category.rawValue] ?? []) {
                let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
                keywords.append(trimmed)
            }
            merged[category] = keywords
        }
        return merged
    }

    /// Merged keyword table keyed by `HapticCategory.rawValue`, ready to be
    /// stored in `GameProfile.categoryKeywords`.
    func keywordTable(for preferences: EnhancedEnginePreferences) -> [String: [String]] {
        Self.keywordTable(customKeywords: preferences.customKeywords)
    }

    static func keywordTable(customKeywords: [String: [String]]) -> [String: [String]] {
        let merged = mergedKeywords(customKeywords)
        return Dictionary(uniqueKeysWithValues: HapticCategory.allCases.map { category in
            (category.rawValue, merged[category] ?? [])
        })
    }

    /// Keeps only known categories, trims entries and removes duplicates while
    /// preserving the user's order.
    static func sanitizedKeywords(_ custom: [String: [String]]) -> [String: [String]] {
        // Tolerate hand-edited files that use different casing for the key.
        var byCategory: [HapticCategory: [String]] = [:]
        for (rawKey, values) in custom {
            guard let category = HapticCategory(rawValue: rawKey)
                    ?? HapticCategory.allCases.first(where: { $0.rawValue.lowercased() == rawKey.lowercased() })
            else { continue }
            byCategory[category, default: []].append(contentsOf: values)
        }

        var result: [String: [String]] = [:]
        for category in HapticCategory.allCases {
            var keywords: [String] = []
            var seen: Set<String> = []
            for keyword in byCategory[category] ?? [] {
                let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
                keywords.append(trimmed)
            }
            if !keywords.isEmpty { result[category.rawValue] = keywords }
        }
        return result
    }

    // MARK: - Normalization

    /// Repairs values that a hand-edited or older file may contain, so the rest
    /// of the app can trust the model.
    static func normalized(_ preferences: EnhancedEnginePreferences) -> EnhancedEnginePreferences {
        var result = preferences
        let name = preferences.presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        result.presetName = name.isEmpty ? "custom" : name
        result.maxPrototypesPerCategory = min(max(preferences.maxPrototypesPerCategory, 0), 1000)
        result.customKeywords = sanitizedKeywords(preferences.customKeywords)
        return result
    }
}
