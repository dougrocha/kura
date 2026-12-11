import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let icon = UIImageView(image: UIImage(systemName: "photo.badge.plus"))
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        // The app's Appearance setting: "light", "dark", or "system".
        overrideUserInterfaceStyle = switch ShareInbox.defaults.string(forKey: "appearance") {
        case "light": .light
        case "dark": .dark
        default: .unspecified
        }
        view.backgroundColor = .systemBackground
        icon.tintColor = .label
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        label.text = "Adding to Kura"
        label.font = .preferredFont(forTextStyle: .headline)
        let stack = UIStackView(arrangedSubviews: [icon, label])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        Task {
            let saved = await save(providers)
            icon.image = UIImage(systemName: saved > 0 ? "checkmark.circle.fill" : "exclamationmark.circle")
            label.text = saved > 0 ? "Added to Kura" : "Kura can't add that"
            try? await Task.sleep(for: .seconds(saved > 0 ? 0.8 : 1.5))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func save(_ providers: [NSItemProvider]) async -> Int {
        guard let inbox = ShareInbox.inbox, let staging = ShareInbox.staging else { return 0 }
        var saved = 0
        for provider in providers {
            let types = provider.registeredContentTypes.filter { $0.conforms(to: .image) }
            let stored: [UTType] = [.png, .jpeg, .gif, .webP]
            let movie = provider.registeredContentTypes.first { $0.conforms(to: .movie) }
            guard let type = types.first(where: { type in stored.contains { type.conforms(to: $0) } }) ?? types.first ?? movie
            else { continue }
            let folder = UUID().uuidString
            let copied = await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    continuation.resume(returning: url.flatMap { Stash.copy($0, to: staging.appending(path: folder)) })
                }
            }
            if copied == true, Stash.move(staging.appending(path: folder), to: inbox.appending(path: folder)) { saved += 1 }
        }
        return saved
    }
}

private enum Stash {
    static func copy(_ file: URL, to folder: URL) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: file, to: folder.appending(path: file.lastPathComponent))
            return true
        } catch {
            return false
        }
    }

    static func move(_ folder: URL, to destination: URL) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: folder, to: destination)
            return true
        } catch {
            return false
        }
    }
}
