import Foundation

@MainActor
final class Usage {
    struct Entry: Codable, Equatable, Sendable {
        var count: Int
        var last: Date
    }

    private let defaults: UserDefaults
    private let key = "quickPick.usage"
    private(set) var entries: [String: Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = (defaults.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func record(_ hash: String, at now: Date = .now) {
        var entry = entries[hash] ?? Entry(count: 0, last: now)
        entry.count += 1
        entry.last = now
        entries[hash] = entry
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }

    nonisolated static func score(_ entry: Entry?, now: Date) -> Double {
        guard let entry else { return 0 }
        let weeks = max(now.timeIntervalSince(entry.last), 0) / (7 * 24 * 3600)
        return Double(entry.count) * pow(0.5, weeks)
    }

    nonisolated static func ordered(_ images: [KuraImage], by entries: [String: Entry], now: Date = .now) -> [KuraImage] {
        let ranked = images.enumerated().map { offset, image in
            Ranked(offset: offset, image: image, score: score(entries[image.hash], now: now))
        }
        return ranked.sorted { $0.precedes($1) }.map(\.image)
    }

    private struct Ranked {
        let offset: Int
        let image: KuraImage
        let score: Double

        func precedes(_ other: Ranked) -> Bool {
            score != other.score ? score > other.score : offset < other.offset
        }
    }
}
