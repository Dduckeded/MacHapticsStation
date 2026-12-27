import Foundation

// MARK: - Runtime classifier
//
// With a profile: k-NN (k = 5, Euclidean) over GameProfile.prototypes.
// Majority vote; ties break toward the nearest neighbour among the tied labels.
//
// Without a profile (or with empty prototypes): a small heuristic on the
// 29-dim feature shape. Thresholds are intentionally coarse — they only
// need to drive a plausible rumble category for the smoke test / fallback.
//
// Heuristic (evaluated in order):
//   1. Very high flux + high RMS + broadband (mid centroid) → explosion
//      if flux is extreme, otherwise impact.
//   2. High centroid + elevated flux → gunshot; high centroid + modest
//      flux / short UI-like click → ui.
//   3. Low flux + steady mid/high RMS → music; low flux + low RMS → ambient.
//   4. Low centroid + sustained energy → vehicle.
//   5. High ZCR + low/mid RMS → footstep.
//   6. Mid RMS + speech-like centroid → voice.
//   7. Else → other.

final class HapticClassifier {
    private let profile: GameProfile?
    private let labeledPrototypes: [(HapticCategory, [Float])]

    init(profile: GameProfile?) {
        self.profile = profile
        var labeled: [(HapticCategory, [Float])] = []
        if let profile {
            for (raw, vectors) in profile.prototypes {
                guard let category = HapticCategory(rawValue: raw) else { continue }
                for vector in vectors where vector.count == AudioFeatureSpec.dimension {
                    labeled.append((category, vector))
                }
            }
        }
        labeledPrototypes = labeled
    }

    var usesProfile: Bool { !labeledPrototypes.isEmpty }

    func classify(_ features: [Float]) -> HapticCategory {
        guard features.count == AudioFeatureSpec.dimension else { return .other }
        if usesProfile {
            return classifyKNN(features)
        }
        return classifyHeuristic(features)
    }

    func gains(for category: HapticCategory) -> HapticGains {
        if let custom = profile?.hapticGains[category.rawValue] {
            return custom
        }
        return ProfileDefaults.gains[category] ?? ProfileDefaults.gains[.other]!
    }

    // MARK: - kNN

    private func classifyKNN(_ features: [Float]) -> HapticCategory {
        let k = min(5, labeledPrototypes.count)
        var best: [(distance: Float, category: HapticCategory)] = []
        best.reserveCapacity(k)

        for (category, prototype) in labeledPrototypes {
            let distance = euclidean(features, prototype)
            if best.count < k {
                best.append((distance, category))
                if best.count == k {
                    best.sort { $0.distance < $1.distance }
                }
            } else if distance < best[k - 1].distance {
                best[k - 1] = (distance, category)
                best.sort { $0.distance < $1.distance }
            }
        }
        if best.count < k {
            best.sort { $0.distance < $1.distance }
        }
        guard !best.isEmpty else { return .other }

        var votes: [HapticCategory: Int] = [:]
        for item in best {
            votes[item.category, default: 0] += 1
        }
        let top = votes.values.max() ?? 0
        let tied = votes.filter { $0.value == top }.map(\.key)
        if tied.count == 1 {
            return tied[0]
        }
        // Ties → nearest neighbour among the tied labels.
        for item in best where tied.contains(item.category) {
            return item.category
        }
        return best[0].category
    }

    private func euclidean(_ a: [Float], _ b: [Float]) -> Float {
        var sum: Float = 0
        let n = min(a.count, b.count)
        for i in 0..<n {
            let d = a[i] - b[i]
            sum += d * d
        }
        return sqrt(sum)
    }

    // MARK: - Heuristic fallback

    private func classifyHeuristic(_ f: [Float]) -> HapticCategory {
        let flux = f[24]
        let centroidHz = exp2(f[25]) - 1
        let rolloffHz = exp2(f[26]) - 1
        let rms = f[27]
        let zcr = f[28]
        let broadband = rolloffHz > 4000 && centroidHz > 800 && centroidHz < 5000

        if flux > 0.35 && rms > 0.45 {
            if broadband && flux > 0.8 { return .explosion }
            return .impact
        }
        if centroidHz > 3500 && flux > 0.25 {
            return .gunshot
        }
        if centroidHz > 2500 && rms > 0.15 && flux > 0.12 {
            return .ui
        }
        if flux < 0.08 && rms > 0.35 {
            return .music
        }
        if flux < 0.06 && rms > 0.08 && rms <= 0.35 {
            return .ambient
        }
        if centroidHz < 400 && rms > 0.2 && flux < 0.2 {
            return .vehicle
        }
        if zcr > 0.12 && rms > 0.12 && rms < 0.45 && flux > 0.08 {
            return .footstep
        }
        if rms > 0.18 && centroidHz > 300 && centroidHz < 1800 && flux < 0.2 {
            return .voice
        }
        if rms < 0.06 {
            return .ambient
        }
        return .other
    }
}
