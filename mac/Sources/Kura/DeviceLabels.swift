import Foundation

/// A name and icon this device gives a paired device. They stay on this device: each one pairs with different
/// devices, so there is nothing to share. Keyed by fingerprint, so they survive the other device renaming itself.
struct DeviceLabel: Codable, Equatable, Sendable {
    var name: String?
    var icon: String?

    var isEmpty: Bool { name == nil && icon == nil }

    init(name: String? = nil, icon: String? = nil) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
        self.icon = icon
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

    /// Sets only the fields `label` has, keeping the rest: pairing again with just a name keeps the icon.
    func merge(_ label: DeviceLabel, for fingerprint: String) {
        var merged = all[fingerprint] ?? DeviceLabel()
        if let name = label.name { merged.name = name }
        if let icon = label.icon { merged.icon = icon }
        set(merged, for: fingerprint)
    }

    func remove(_ fingerprint: String) {
        set(DeviceLabel(), for: fingerprint)
    }
}

/// The icons a device can be shown with.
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
