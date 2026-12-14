import Foundation

struct DeviceLabel: Codable, Equatable, Sendable {
    var name: String?
    var icon: String?

    var isEmpty: Bool { name == nil && icon == nil }

    init(name: String? = nil, icon: String? = nil) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
        self.icon = icon
    }

    func applying(_ partial: DeviceLabel) -> DeviceLabel {
        var result = self
        if let name = partial.name { result.name = name }
        if let icon = partial.icon { result.icon = icon }
        return result
    }
}

struct DeviceLabels {
    private let defaults: UserDefaults
    private static let key = "deviceLabels"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var all: [String: DeviceLabel] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: DeviceLabel].self, from: data)) ?? [:]
    }

    func set(_ label: DeviceLabel, for fingerprint: String) {
        var labels = all
        labels[fingerprint] = label.isEmpty ? nil : label
        defaults.set(try? JSONEncoder().encode(labels), forKey: Self.key)
    }

    func applyPartial(_ partial: DeviceLabel, for fingerprint: String) {
        set((all[fingerprint] ?? DeviceLabel()).applying(partial), for: fingerprint)
    }

    func remove(_ fingerprint: String) {
        set(DeviceLabel(), for: fingerprint)
    }
}

enum DeviceIcon: String, CaseIterable, Identifiable {
    case laptop = "laptopcomputer"
    case desktop = "desktopcomputer"
    case macMini = "macmini"
    case server = "server.rack"
    case pc = "pc"
    case phone = "iphone"
    case tablet = "ipad"

    var id: Self { self }
    var symbol: String { rawValue }

    var title: String {
        switch self {
        case .laptop: "Laptop"
        case .desktop: "Desktop"
        case .macMini: "Mac mini"
        case .server: "Server"
        case .pc: "PC"
        case .phone: "iPhone"
        case .tablet: "iPad"
        }
    }
}
