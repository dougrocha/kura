import SwiftUI
import UniformTypeIdentifiers

struct ImageDetail: View {
    @AppStorage(GIFPlayback.key) private var playback = GIFPlayback.selected
    @Environment(LibraryModel.self) private var library
    @Environment(PictureFlights.self) private var flights
    let image: KuraImage
    @State private var renaming: String?
    @State private var belowHeight: CGFloat = 190

    private static let margin: CGFloat = 24
    private static let top: CGFloat = 10
    private static let bottom: CGFloat = 20
    private static let column: ClosedRange<CGFloat> = 300...560

    private var facts: ImageFacts? { library.facts[image.hash] }

    private var info: String {
        var parts = [image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"]
        if let duration = facts?.duration { parts.append("\(max(1, Int(duration.rounded()))) s") }
        if let facts { parts.append("\(facts.width) × \(facts.height)") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        GeometryReader { pane in
            let picture = pictureSize(in: pane.size)
            let column = min(min(max(picture.width, Self.column.lowerBound), Self.column.upperBound), pane.size.width - 2 * Self.margin)
            ScrollView {
                VStack(spacing: Box.gap) {
                    preview.frame(width: picture.width, height: picture.height)
                    details
                        .frame(width: column)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { belowHeight = $0 }
                }
                .padding(.horizontal, Self.margin)
                .padding(.top, Self.top)
                .padding(.bottom, Self.bottom)
                .frame(maxWidth: .infinity, minHeight: pane.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onChange(of: library.renameRequests) { renaming = library.selected?.hash }
        .task(id: image.hash) { _ = await library.facts(for: image) }
    }

    private func pictureSize(in pane: CGSize) -> CGSize {
        let ratio = max(facts.map { $0.size.width / max($0.size.height, 1) } ?? 1, 0.1)
        let height = max(pane.height - belowHeight - Box.gap - Self.top - Self.bottom, 140)
        let width = max(min(pane.width - 2 * Self.margin, height * ratio), 1)
        return CGSize(width: width.rounded(), height: (width / ratio).rounded())
    }

    private var preview: some View {
        AnimatedImage(
            image, client: library.client, maxPixel: 1000, playing: true, badgeInset: 12, togglable: true,
            autoplay: playback != .never
        ) {
            Picture(image: image, fill: false)
        }
        .id(image.hash)
        .clipShape(.rect(cornerRadius: Box.corner, style: .continuous))
        .burstOnCopy(image, cornerRadius: Box.corner)
        .opacity(flights.arriving == image.hash ? 0 : 1)
        .onGeometryChange(for: PictureFlights.Shown?.self) { [hash = image.hash, known = facts != nil] picture in
            known ? PictureFlights.Shown(hash: hash, frame: picture.frame(in: .global)) : nil
        } action: { flights.show($0) }
    }

    private var details: some View {
        VStack(spacing: Box.gap) {
            VStack(alignment: .leading, spacing: 0) {
                NameField(image: image, editing: Binding(
                    get: { renaming == image.hash },
                    set: { renaming = $0 ? image.hash : nil }
                ))
                Text(info)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Box.inset)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: Box.small) {
                TagBox(image: image)
                TextBox(image: image)
            }
            ImageActions(image: image)
        }
        .id(image.hash)
    }
}

struct Picture: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let fill: Bool
    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        let source = library.thumbnail(image, size: .preview)
        Color.clear
            .overlay {
                if let still = loaded ?? cached(.preview) ?? cached(.grid) {
                    Image(decorative: still, scale: 2).resizable().interpolation(.high)
                        .aspectRatio(contentMode: fill ? .fill : .fit)
                } else if failed {
                    ContentUnavailableView("Can't Load Image", systemImage: "exclamationmark.triangle")
                } else {
                    Color(nsColor: .quaternarySystemFill)
                }
            }
            .task(id: source) {
                guard let source else { return }
                loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels)
                failed = loaded == nil
            }
    }

    private func cached(_ size: ThumbnailSize) -> CGImage? {
        guard let source = library.thumbnail(image, size: size) else { return nil }
        return ThumbnailLoader.cached(source, maxPixel: size == .preview ? source.pixels : Thumbnail.pixels)
    }
}

private struct ImageActions: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage

    var body: some View {
        HStack(spacing: Box.small) {
            RoundButton(symbol: "trash", label: "Delete") { library.requestDelete() }
            Button("Copy") { Task { await library.copy(image) } }
                .wideButton(prominent: true)
                .help("Copy the image (⌘C)")
            ShareLink(item: SharedImage(client: library.client, image: image), preview: SharePreview(image.name)) {
                RoundSymbol(symbol: "square.and.arrow.up")
            }
            .roundButton()
            .disabled(library.client == nil)
            .help("Share")
            .accessibilityLabel("Share")
        }
    }
}

private struct SharedImage: Transferable {
    let client: KuraClient?
    let image: KuraImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { shared in
            guard let client = shared.client else { throw URLError(.cannotConnectToHost) }
            let data = try await client.file(shared.image)
            let type = shared.image.mimeType.flatMap { UTType(mimeType: $0) } ?? .image
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = shared.image.name.replacing("/", with: "-")
            let file = folder.appending(path: type.preferredFilenameExtension.map { "\(name).\($0)" } ?? name)
            try data.write(to: file)
            return SentTransferredFile(file, allowAccessingOriginalFile: false)
        }
    }
}
