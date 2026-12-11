import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingSettings = false
    @State private var shapes = AspectRatios()
    @AppStorage("libraryColumns") private var chosenColumns = 0
    @State private var width: CGFloat = 0
    @State private var editing: String?
    /// One delete confirmation for the whole grid: one per tile is costly to keep up as tiles move.
    @State private var deleting: KuraImage?
    @State private var position = ScrollPosition()
    @State private var probe = ScrollProbe()
    @State private var levels = Levels()
    @State private var motion = GridMotion()
    /// The tiles that exist while a pinch runs: they change only when the levels it is between change.
    @State private var cast: [Placed]?
    @State private var pinchLive = false
    @State private var clock = FrameClock()
    // Set while fingers are down; resets when they lift or the scroll view cancels the pinch.
    @GestureState private var pinching = false
    @FocusState private var searchFocused: Bool
    @State private var scrollStep = 0

    var body: some View {
        @Bindable var library = library
        // Shapes learned while a pinch runs wait for its end, so the layouts it moves between hold still.
        if probe.zoom == nil {
            levels.update(images: library.visibleImages, shapes: shapes, width: width - 2 * Self.margin)
        }
        let tiles = cast ?? restPlacements()
        return NavigationStack {
            ScrollView {
                Masonry(tiles: tiles, motion: motion, size: CGSize(width: levels.width, height: contentHeight)) { image in
                    GridCell(image: image, ratio: shapes[image.hash]) { editing = image.hash } delete: {
                        deleting = image
                    } measured: { ratio in
                        shapes.record(ratio, for: image.hash)
                    }
                    .equatable()
                }
                .padding(.horizontal, Self.margin)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { ScrollViewFinder { probe.scrollView = $0 } }
            }
            .scrollPosition($position)
            .refreshable { await library.refresh() }
            .onScrollGeometryChange(for: CGFloat.self, of: \.containerSize.width) { width = $1 }
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geometry in
                ScrollSnapshot(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    container: geometry.containerSize.height,
                    top: geometry.contentInsets.top, bottom: geometry.contentInsets.bottom)
            } action: { _, new in
                probe.snapshot = new
                // Only redraw the grid when the scroll crosses a step, so tiles near the screen exist.
                let step = Int(new.offset / Self.step)
                if step != scrollStep { scrollStep = step }
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($pinching) { _, pinching, _ in pinching = true }
                    .onChanged { pinchChanged(magnification: $0.magnification, velocity: $0.velocity, at: $0.startLocation) }
                    .onEnded { _ in release() }
            )
            .onChange(of: pinching) { _, down in if !down { release() } }
            .overlay { status }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let message = library.searchError {
                    SearchFallbackLine(message: message) { library.retrySearch() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .notice(library.notice, at: .bottom) { library.dismissNotice() }
            // A bar, not an inset: the last row scrolls clear of it, and the grid fades to plain
            // background under it, so the glass never takes on the colours of the tiles.
            .safeAreaBar(edge: .bottom, spacing: 8) { bottomBar }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .scrollDismissesKeyboard(.immediately)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })) { edited in
                ImageEditor(hash: edited.id)
            }
            .confirmationDialog(
                "Delete \(deleting?.name ?? "")?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible, presenting: deleting
            ) { image in
                Button("Delete", role: .destructive) { Task { await library.delete(image) } }
            }
            .onChange(of: picked) { add() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
    }

    nonisolated private static let margin: CGFloat = 8
    nonisolated private static let step: CGFloat = 300

    /// Settings, search and add, as three pieces of glass floating over the grid.
    private var bottomBar: some View {
        @Bindable var library = library
        return GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape").barIcon()
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Settings")

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $library.searchText)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !library.searchText.isEmpty {
                        Button { library.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Search")
                    }
                }
                .font(.body)
                .padding(.horizontal, 16)
                .frame(height: Self.barHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
                .onTapGesture { searchFocused = true }

                PhotosPicker(selection: $picked, matching: .any(of: [.images, .videos])) {
                    Image(systemName: "plus").barIcon()
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(library.client == nil)
                .accessibilityLabel("Add")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }

    nonisolated static let barHeight: CGFloat = 48

    @ViewBuilder private var status: some View {
        if library.cantOpen, let error = library.error {
            ContentUnavailableView {
                Label("Can't Open Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await library.retry() } }
            }
        } else if library.isOpening {
            ProgressView("Opening library…")
        } else if !library.searchText.isEmpty && library.visibleImages.isEmpty {
            ContentUnavailableView.search(text: library.searchText)
        } else if library.images.isEmpty {
            ContentUnavailableView {
                Text("No Images Yet")
            } description: {
                Text("Tap + or share images to Kura.")
            }
        }
    }

    private func add() {
        let items = picked
        guard !items.isEmpty else { return }
        picked = []
        Task {
            var images: [NewImage] = []
            var movies: [URL] = []
            for item in items {
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                        movies.append(movie.file)
                        images.append(.file(movie.file))
                    }
                } else if let data = try? await item.loadTransferable(type: Data.self) {
                    images.append(.data(data, fileName: nil))
                }
            }
            await library.add(images)
            for movie in movies { try? FileManager.default.removeItem(at: movie.deletingLastPathComponent()) }
        }
    }
}

extension LibraryView {
    /// The column count at rest: the one chosen last, or what suits the width.
    private var columns: Int {
        min(max(chosenColumns > 0 ? chosenColumns : max(2, Int(width / 180)), Levels.fewest), levels.most)
    }

    /// The stretch of the grid that has tiles at rest: the screen and half a screen either side,
    /// about what a pinch draws, so ending one doesn't make many tiles at once.
    private var window: ClosedRange<CGFloat> {
        let top = CGFloat(scrollStep) * Self.step
        let screen = max(probe.snapshot.container, 800)
        return (top - screen * 0.5)...(top + screen * 1.5 + Self.step)
    }

    /// While the fingers are down the grid is as tall as its tallest level, so the scroll view never
    /// clamps the offset mid pinch; at rest and while settling it is the height of the chosen level.
    private var contentHeight: CGFloat {
        pinchLive ? levels.tallest : levels.at(columns).height
    }

    /// The tiles near the screen at rest, in their frames.
    private func restPlacements() -> [Placed] {
        guard levels.width > 0 else { return [] }
        let frames = levels.at(columns)
        let window = window
        return frames.images.compactMap { image in
            guard let frame = frames.frames[image.hash], frame.maxY >= window.lowerBound,
                frame.minY <= window.upperBound else { return nil }
            return Placed(id: image.hash, image: image, base: frame.size, frame: frame, opacity: 1)
        }
    }

    /// Puts every tile where the pinch has it. Tiles read their place from `motion`, so a frame of the
    /// pinch redraws only the tiles; the grid is made again only when the set of tiles changes.
    private func show() {
        guard let zoom = probe.zoom else { return }
        let placed = zoom.placements(in: levels)
        var poses = [String: Pose](minimumCapacity: placed.count)
        for tile in placed { poses[tile.id] = Pose(frame: tile.frame, opacity: tile.opacity) }
        motion.poses = poses
        if !motion.active { motion.active = true }
        let ids = placed.map(\.id)
        if ids != probe.shown {
            probe.shown = ids
            cast = placed
        }
    }

    private func finish() {
        probe.zoom = nil
        probe.shown = []
        cast = nil
        motion.active = false
        motion.poses = [:]
    }

    private static let perColumn = log(1.35)

    private func pinchChanged(magnification: CGFloat, velocity: CGFloat, at location: CGPoint) {
        if probe.zoom?.live != true { begin(at: location) }
        guard var zoom = probe.zoom else { return }
        let most = CGFloat(levels.most), fewest = CGFloat(Levels.fewest)
        let raw = zoom.start - log(max(magnification, 0.01)) / Self.perColumn
        // Past the first or last level the grid only gives a little, as a scale around the fingers.
        var z = raw
        zoom.k = 1
        if raw > most {
            z = most
            zoom.k = exp(-Self.rubber(raw - most) * Self.perColumn)
        } else if raw < fewest {
            z = fewest
            zoom.k = exp(Self.rubber(fewest - raw) * Self.perColumn)
        }
        zoom.lo = min(Int(z.rounded(.down)), max(levels.most - 1, Levels.fewest))
        zoom.f = z - CGFloat(zoom.lo)
        zoom.velocity = raw == z ? -velocity / (max(magnification, 0.01) * Self.perColumn) : 0
        probe.zoom = zoom
        show()
    }

    private static func rubber(_ x: CGFloat) -> CGFloat {
        let limit: CGFloat = 0.6
        return limit * (1 - 1 / (1 + x / limit))
    }

    /// Picks the tile under the fingers from where tiles are drawn now, so a pinch that starts
    /// while the last one settles carries on from there.
    private func begin(at location: CGPoint) {
        clock.stop()
        let shot = probe.snapshot
        let offset = shot.offset - shot.top
        let point = CGPoint(x: location.x - Self.margin, y: location.y + offset)
        let drawn = probe.zoom?.placements(in: levels) ?? restPlacements()
        guard let hit = drawn.first(where: { $0.opacity > 0.5 && $0.frame.contains(point) })
            ?? drawn.min(by: { $0.frame.center.distance(to: point) < $1.frame.center.distance(to: point) })
        else { return }
        let within = CGPoint(
            x: min(max((point.x - hit.frame.minX) / max(hit.frame.width, 1), 0), 1),
            y: min(max((point.y - hit.frame.minY) / max(hit.frame.height, 1), 0), 1))
        let lo = probe.zoom?.lo ?? min(columns, max(levels.most - 1, Levels.fewest))
        let f = probe.zoom.map { min(max($0.f, 0), 1) } ?? CGFloat(columns - lo)
        let screen = (offset - shot.container * 0.2)...(offset + shot.container * 1.2)
        probe.zoom = Zoom(
            anchor: hit.image.hash, within: within, point: point, lo: lo, f: f, levels: levels, screen: screen)
        pinchLive = true
    }

    /// The level eases to the nearest whole column count, or the next one if the fingers were moving
    /// fast, on one spring from where it is. In the same moment the shift that kept the picture under the
    /// fingers becomes the scroll offset, so nothing moves.
    private func release() {
        guard var zoom = probe.zoom, zoom.live else { return }
        let z = CGFloat(zoom.lo) + zoom.f
        let projected = z + zoom.velocity * 0.15
        let target = min(max(Int(projected.rounded()), zoom.lo), min(zoom.lo + 1, levels.most))
        let shift = zoom.shift(at: target)
        let shot = probe.snapshot
        let height = levels.at(target).height
        let furthest = max(height + shot.top + shot.bottom - shot.container, 0)
        let wanted = shot.offset - shift.y
        let offset = min(max(wanted, 0), furthest)
        zoom.live = false
        zoom.baseY = shift.y
        zoom.clampY = offset - wanted
        let settled = levels.at(target)
        let screen = (offset - shot.top - shot.container * 0.2)...(offset - shot.top + shot.container * 1.2)
        zoom.reveal(
            settled.frames.filter { $0.value.maxY >= screen.lowerBound && $0.value.minY <= screen.upperBound }.map(\.key),
            at: target, in: levels)
        let from = (f: zoom.f, k: zoom.k, velocity: zoom.velocity)
        let to = CGFloat(target - zoom.lo)
        probe.zoom = zoom
        pinchLive = false
        chosenColumns = target
        show()
        // Straight on the scroll view, so the new offset lands in the same frame as the new layout.
        if let scrollView = probe.scrollView {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: offset - shot.top), animated: false)
        } else {
            position.scrollTo(y: offset)
        }
        let spring = Spring(from: from.f, to: to, velocity: from.velocity)
        let hold = Spring(from: 1, to: 0, velocity: 0)
        let duration = max(spring.duration, hold.duration)
        clock.run { t in
            guard probe.zoom?.live == false else { return false }
            if t >= duration {
                finish()
                return false
            }
            let h = hold.value(at: t)
            probe.zoom?.f = spring.value(at: t)
            probe.zoom?.hold = h
            probe.zoom?.k = 1 + (from.k - 1) * h
            show()
            return true
        }
    }
}

private extension Image {
    func barIcon() -> some View {
        font(.title3)
            .foregroundStyle(.tint)
            .frame(width: LibraryView.barHeight, height: LibraryView.barHeight)
            .contentShape(.circle)
    }
}

private struct ScrollSnapshot: Equatable {
    var offset: CGFloat = 0
    var container: CGFloat = 0
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

/// What the pinch needs from the scroll view without redrawing the grid on every scroll.
private final class ScrollProbe {
    var snapshot = ScrollSnapshot()
    var zoom: Zoom?
    /// The tiles `cast` holds, in order.
    var shown: [String] = []
    weak var scrollView: UIScrollView?
}

/// Finds the UIKit scroll view behind the SwiftUI one.
private struct ScrollViewFinder: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Finder {
        let view = Finder()
        view.found = found
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Finder, context: Context) {}

    final class Finder: UIView {
        var found: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let next = view {
                if let scrollView = next as? UIScrollView {
                    found?(scrollView)
                    return
                }
                view = next.superview
            }
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}

private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

/// One pinch, from the fingers touching down until the grid settles. The level is `lo + f`: `f` runs
/// from 0 to 1 between the `lo` and `lo + 1` column layouts. A tile on screen in both layouts moves
/// and resizes between its two frames; a tile on screen in only one fades in or out in its own slot.
/// Each layout is shifted so the picture under the fingers stays under them.
private struct Zoom {
    var live = true
    var lo: Int
    var f: CGFloat
    /// A little scale around the fingers past the first and last levels.
    var k: CGFloat = 1
    /// 1 while the fingers are down, easing to 0 as the grid settles into its columns.
    var hold: CGFloat = 1
    /// The shift that became the scroll offset on release, and what the scroll view couldn't take.
    var baseY: CGFloat = 0
    var clampY: CGFloat = 0
    /// Level change per second, from the fingers.
    var velocity: CGFloat = 0
    let start: CGFloat
    /// Per level, from the fewest columns: how far that layout is moved to keep the picture under the fingers.
    private let shifts: [CGPoint]
    /// Per tile, one bit per level for being on screen in that level.
    private var seen: [String: UInt16]
    private var cast: [KuraImage]
    private let anchor: String
    private let point: CGPoint

    init(anchor: String, within: CGPoint, point: CGPoint, lo: Int, f: CGFloat, levels: Levels, screen: ClosedRange<CGFloat>) {
        self.anchor = anchor
        self.point = point
        self.lo = lo
        self.f = f
        start = CGFloat(lo) + f
        var shifts: [CGPoint] = []
        var seen: [String: UInt16] = [:]
        for columns in Levels.fewest...levels.most {
            let frames = levels.at(columns)
            let frame = frames.frames[anchor] ?? .zero
            // Only up and down: across, each layout keeps the full width.
            let shift = CGPoint(x: 0, y: point.y - (frame.minY + within.y * frame.height))
            shifts.append(shift)
            // On the way to more columns a layout is drawn smaller, around the fingers, by as much as
            // the next one's tiles are smaller: it needs that much more of itself to fill the screen.
            let grow = columns < levels.most ? frames.columnWidth / levels.at(columns + 1).columnWidth : 1
            let reach = (point.y - (point.y - screen.lowerBound) * grow)...(point.y + (screen.upperBound - point.y) * grow)
            let bit = UInt16(1) << (columns - Levels.fewest)
            for (hash, frame) in frames.frames
            where frame.maxY + shift.y >= reach.lowerBound && frame.minY + shift.y <= reach.upperBound {
                seen[hash, default: 0] |= bit
            }
        }
        self.shifts = shifts
        self.seen = seen
        cast = levels.at(Levels.fewest).images.filter { seen[$0.hash] != nil }
    }

    func shift(at columns: Int) -> CGPoint { shifts[columns - Levels.fewest] }

    /// Counts these tiles as on screen in a level: the ones the grid will show at rest once it settles
    /// there, so none is missing as it settles.
    mutating func reveal(_ hashes: [String], at columns: Int, in levels: Levels) {
        let bit = UInt16(1) << (columns - Levels.fewest)
        for hash in hashes { seen[hash, default: 0] |= bit }
        cast = levels.at(Levels.fewest).images.filter { seen[$0.hash] != nil }
    }

    /// The level whose tile sizes the tiles are laid out at for this pinch.
    var home: Int { Int(start.rounded()) }

    func placements(in levels: Levels) -> [Placed] {
        let a = lo, b = min(lo + 1, levels.most)
        let framesA = levels.at(a), framesB = levels.at(b)
        let framesHome = levels.at(home)
        let shiftA = shift(at: a), shiftB = shift(at: b)
        let bitA = UInt16(1) << (a - Levels.fewest), bitB = UInt16(1) << (b - Levels.fewest)
        let fade = min(max(f, 0), 1)
        // Each layout zooms as one piece around the fingers, from its own size to the other's.
        let size = lerp(framesA.columnWidth, framesB.columnWidth, f)
        let scaleA = size / framesA.columnWidth, scaleB = size / framesB.columnWidth
        // Once the fingers lift, the shift that kept the picture under them goes into the scroll offset.
        let after = CGPoint(x: 0, y: clampY * hold - baseY)
        let center = CGPoint(x: point.x + after.x, y: point.y + after.y)
        let scale = k
        func place(_ rect: CGRect, _ shift: CGPoint, _ zoom: CGFloat) -> CGRect {
            let s = zoom * scale
            return CGRect(
                x: center.x + (rect.minX + shift.x - point.x) * s, y: center.y + (rect.minY + shift.y - point.y) * s,
                width: rect.width * s, height: rect.height * s)
        }
        // A tile on screen in both layouts moves between its two slots when they are close. One
        // that goes further, or is on screen in only one, fades out of its old slot and into its
        // new one, so the grid reads as two layouts crossfading around the fingers, not as tiles
        // flying across it.
        let near = min(framesA.columnWidth, framesB.columnWidth) * 0.6
        let outgoing = 1 - fade, incoming = fade
        let strongOut = min(1, 2 * outgoing), strongIn = min(1, 2 * incoming)
        var placed: [Placed] = []
        placed.reserveCapacity(cast.count)
        for image in cast {
            let bits = seen[image.hash] ?? 0
            let inA = bits & bitA != 0, inB = bits & bitB != 0
            guard inA || inB, let ra = framesA.frames[image.hash], let rb = framesB.frames[image.hash] else { continue }
            let atA = place(ra, shiftA, scaleA), atB = place(rb, shiftB, scaleB)
            let base = framesHome.frames[image.hash]?.size ?? ra.size
            if inA && inB {
                let apart = hypot(ra.midX + shiftA.x - rb.midX - shiftB.x, ra.midY + shiftA.y - rb.midY - shiftB.y)
                if apart <= near {
                    let frame = CGRect(
                        x: lerp(atA.minX, atB.minX, f), y: lerp(atA.minY, atB.minY, f),
                        width: lerp(atA.width, atB.width, f), height: lerp(atA.height, atB.height, f))
                    placed.append(Placed(id: image.hash, image: image, base: base, frame: frame, opacity: 1))
                } else {
                    // Two views of one picture. When the pinch crosses a level the two trade places, at
                    // a moment one of them is unseen, so the trade can't be seen.
                    placed.append(Placed(id: image.hash, image: image, base: base, frame: atA, opacity: strongOut))
                    placed.append(Placed(id: "ghost " + image.hash, image: image, base: base, frame: atB, opacity: strongIn))
                }
            } else if inA {
                placed.append(Placed(id: image.hash, image: image, base: base, frame: atA, opacity: outgoing))
            } else {
                placed.append(Placed(id: image.hash, image: image, base: base, frame: atB, opacity: incoming))
            }
        }
        return placed
    }
}

/// The grid's layout at every column count it can zoom through, made when first asked for and kept
/// until the pictures, their shapes or the width change.
private final class Levels {
    static let fewest = 2
    private var images: [KuraImage] = []
    private var shapes = AspectRatios()
    private(set) var width: CGFloat = 0
    private(set) var most = 6
    private var made: [Int: MasonryFrames] = [:]

    func update(images: [KuraImage], shapes: AspectRatios, width: CGFloat) {
        guard width != self.width || shapes != self.shapes || images != self.images else { return }
        self.images = images
        self.shapes = shapes
        self.width = max(width, 0)
        // A level is worth having when there are pictures to fill it: few pictures, few levels.
        most = min(max(Int(Double(images.count).squareRoot().rounded(.up)) + 1, Self.fewest), 6)
        made = [:]
    }


    func at(_ columns: Int) -> MasonryFrames {
        let columns = min(max(columns, Self.fewest), most)
        if let frames = made[columns] { return frames }
        let frames = MasonryFrames(images: images, shapes: shapes, columns: columns, width: width)
        made[columns] = frames
        return frames
    }

    var tallest: CGFloat { at(Self.fewest).height }
}

/// A spring with response 0.35 and damping 0.85, from a value and velocity to a target.
private struct Spring {
    let to: CGFloat
    private let a: CGFloat
    private let b: CGFloat
    private static let omega = 2 * CGFloat.pi / 0.35
    private static let zeta: CGFloat = 0.85
    private static let damped = omega * (1 - zeta * zeta).squareRoot()

    init(from: CGFloat, to: CGFloat, velocity: CGFloat) {
        self.to = to
        a = from - to
        b = (velocity + Self.zeta * Self.omega * a) / Self.damped
    }

    func value(at t: CGFloat) -> CGFloat {
        to + exp(-Self.zeta * Self.omega * t) * (a * cos(Self.damped * t) + b * sin(Self.damped * t))
    }

    /// When it is within a thousandth of the target for good.
    var duration: CGFloat {
        let size = abs(a) + abs(b)
        return size < 0.001 ? 0 : log(size / 0.001) / (Self.zeta * Self.omega)
    }
}

/// Calls back on every display frame until the callback says stop.
@MainActor private final class FrameClock: NSObject {
    private var link: CADisplayLink?
    private var tick: ((CGFloat) -> Bool)?
    private var started: CFTimeInterval = 0

    func run(_ tick: @escaping (CGFloat) -> Bool) {
        stop()
        self.tick = tick
        started = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        tick = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        if tick?(CGFloat(link.targetTimestamp - started)) == false { stop() }
    }
}

struct AspectRatios: Equatable {
    private var widthOverHeightByHash: [String: CGFloat] = [:]

    subscript(hash: String) -> CGFloat {
        widthOverHeightByHash[hash] ?? 1
    }

    mutating func record(_ widthOverHeight: CGFloat, for hash: String) {
        if widthOverHeightByHash[hash] != widthOverHeight { widthOverHeightByHash[hash] = widthOverHeight }
    }
}

private struct Placed: Identifiable {
    let id: String
    let image: KuraImage
    /// The size the tile is laid out at; it is drawn scaled to `frame`, so zooming moves layers and
    /// never lays a tile out again.
    let base: CGSize
    let frame: CGRect
    let opacity: CGFloat
}

/// The grid: every tile placed by hand, so a tile keeps its identity, and its thumbnail, as it moves
/// and resizes between column counts. Only tiles near the screen exist, which keeps a big library cheap.
private struct Masonry<Cell: View>: View {
    let tiles: [Placed]
    let motion: GridMotion
    let size: CGSize
    @ViewBuilder let cell: (KuraImage) -> Cell

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(tiles) { tile in
                PlacedTile(
                    motion: motion, id: tile.id, base: tile.base, rest: Pose(frame: tile.frame, opacity: tile.opacity),
                    content: cell(tile.image))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// Where a tile is drawn and how opaque.
private struct Pose {
    var frame: CGRect
    var opacity: CGFloat
}

/// Where every tile is drawn while a pinch runs, read by each tile on its own.
@Observable private final class GridMotion {
    var poses: [String: Pose] = [:]
    var active = false
}

/// One tile, laid out once at `base` and drawn scaled into its pose, clipped at the size it is drawn.
private struct PlacedTile<Content: View>: View {
    let motion: GridMotion
    let id: String
    let base: CGSize
    let rest: Pose
    let content: Content

    var body: some View {
        let pose = motion.active ? motion.poses[id] ?? rest : rest
        let scale = CGSize(width: pose.frame.width / max(base.width, 1), height: pose.frame.height / max(base.height, 1))
        // Only drawing changes from frame to frame, never layout: the corners are cut at the laid-out
        // size, rounder by as much as the tile is drawn smaller, so they are drawn 12 points round.
        content
            .frame(width: base.width, height: base.height)
            .clipShape(.rect(cornerRadius: 12 / max((scale.width + scale.height) / 2, 0.01)))
            .scaleEffect(x: scale.width, y: scale.height, anchor: .topLeading)
            .offset(x: pose.frame.minX, y: pose.frame.minY)
            .opacity(pose.opacity)
    }
}

/// Where every tile goes for a column count and width: `MasonryLayout`'s bands turned into frames.
struct MasonryFrames: Equatable {
    static let spacing: CGFloat = 8

    let images: [KuraImage]
    let width: CGFloat
    private(set) var frames: [String: CGRect] = [:]
    private(set) var height: CGFloat = 0
    private(set) var columnWidth: CGFloat = 1

    init(images: [KuraImage], shapes: AspectRatios, columns: Int, width: CGFloat) {
        self.images = images
        self.width = max(width, 0)
        let spacing = Self.spacing
        let columnWidth = max((self.width - CGFloat(columns - 1) * spacing) / CGFloat(max(columns, 1)), 1)
        self.columnWidth = columnWidth
        var y: CGFloat = 0
        for band in MasonryLayout(images: images, shapes: shapes, columns: columns).bands {
            if y > 0 { y += spacing }
            switch band.content {
            case .wide(let image):
                let h = self.width / max(shapes[image.hash], 0.1)
                frames[image.hash] = CGRect(x: 0, y: y, width: self.width, height: h)
                y += h
            case .columns(let stacks):
                var tallest: CGFloat = 0
                for (column, stack) in stacks.enumerated() {
                    var cy = y
                    let x = CGFloat(column) * (columnWidth + spacing)
                    for (index, image) in stack.enumerated() {
                        if index > 0 { cy += spacing }
                        let h = columnWidth / max(shapes[image.hash], 0.4)
                        frames[image.hash] = CGRect(x: x, y: cy, width: columnWidth, height: h)
                        cy += h
                    }
                    tallest = max(tallest, cy - y)
                }
                y += tallest
            }
        }
        height = y
    }
}

struct MasonryLayout {
    struct Band: Identifiable {
        enum Content {
            case columns([[KuraImage]])
            case wide(KuraImage)
        }
        let id: String
        let content: Content
    }

    static let wideFrom: CGFloat = 1.5
    static let levelEnough: CGFloat = 0.35

    private(set) var bands: [Band] = []

    init(images: [KuraImage], shapes: AspectRatios, columns count: Int) {
        let spans = count > 1
        var columns = Array(repeating: [KuraImage](), count: count)
        var heights = Array(repeating: CGFloat.zero, count: count)
        var waitingWide: [KuraImage] = []

        func flush() {
            if columns.contains(where: { !$0.isEmpty }), let first = columns.lazy.compactMap(\.first).first {
                bands.append(Band(id: "columns-\(first.hash)", content: .columns(columns)))
            }
            columns = Array(repeating: [], count: count)
            heights = Array(repeating: 0, count: count)
            for image in waitingWide { bands.append(Band(id: image.hash, content: .wide(image))) }
            waitingWide = []
        }

        for image in images {
            let ratio = shapes[image.hash]
            if spans, ratio >= Self.wideFrom {
                waitingWide.append(image)
            } else {
                let shortest = heights.indices.min { heights[$0] < heights[$1] } ?? 0
                columns[shortest].append(image)
                heights[shortest] += 1 / max(ratio, 0.4)
            }
            let level = (heights.max() ?? 0) - (heights.min() ?? 0) < Self.levelEnough
            if !waitingWide.isEmpty, level { flush() }
        }
        flush()
    }
}

private struct Tile: View {
    let source: ThumbnailSource?
    let ratio: CGFloat
    let measured: (CGFloat) -> Void
    let pixels: Int
    @State private var image: UIImage?

    init(source: ThumbnailSource?, ratio: CGFloat, pixels: Int, measured: @escaping (CGFloat) -> Void) {
        self.source = source
        self.ratio = ratio
        self.pixels = pixels
        self.measured = measured
        // A tile made again by a new column count starts with its picture, so nothing flashes.
        _image = State(initialValue: source.flatMap { ThumbnailLoader.cached($0, maxPixel: pixels) }.map { UIImage(cgImage: $0) })
    }

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(max(ratio, 0.4), contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .contentShape(.rect(cornerRadius: 12))
            .task(id: source) {
                guard let source else { return }
                var loaded = ThumbnailLoader.cached(source, maxPixel: pixels)
                if loaded == nil { loaded = await ThumbnailLoader.load(source, maxPixel: pixels) }
                guard let loaded else { return }
                image = UIImage(cgImage: loaded)
                if loaded.height > 0 { measured(CGFloat(loaded.width) / CGFloat(loaded.height)) }
            }
    }
}

private struct EditedImage: Identifiable {
    let id: String
}

/// Equal when it shows the same picture at the same shape, so moving a tile never redraws its insides.
private struct GridCell: View, Equatable {
    nonisolated static func == (a: GridCell, b: GridCell) -> Bool { a.image == b.image && a.ratio == b.ratio }

    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let ratio: CGFloat
    let edit: () -> Void
    let delete: () -> Void
    let measured: (CGFloat) -> Void
    @Environment(\.displayScale) private var scale
    @State private var copies = 0

    var body: some View {
        CopyPlaying(image) { playing in
            AnimatedImage(
                image, client: library.client, maxPixel: Int(scale * 200), playing: playing, fill: true, badgeInset: 6
            ) {
                Tile(source: library.thumbnail(image, size: .grid), ratio: ratio, pixels: Int(scale * 200), measured: measured)
            }
        }
            // The grid clips each tile at the size it is drawn; these keep the lift and drag previews round.
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 12))
            .contentShape(.dragPreview, .rect(cornerRadius: 12))
            .copyBurst(copies, in: .rect(cornerRadius: 12))
            .onTapGesture { copy() }
            .onDrag { library.dragItem(image) }
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { copy() }
                ShareLink(item: SharedImage(client: library.client, image: image), preview: SharePreview(image.name)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button("Edit", systemImage: "pencil") { edit() }
                Section {
                    Button("Delete", systemImage: "trash", role: .destructive) { delete() }
                }
            } preview: {
                FullImage(client: library.client, image: image, source: library.thumbnail(image, size: .preview), ratio: ratio)
            }
            .accessibilityLabel(image.name)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Copies the image. Touch and hold for more.")
    }

    private func copy() {
        Task {
            if await library.copy(image) { copies += 1 }
        }
    }
}

/// The press-and-hold preview. UIKit renders it outside the grid's view
/// tree, so it takes the client as a value: an environment read would trap.
private struct FullImage: View {
    let client: KuraClient?
    let image: KuraImage
    let source: ThumbnailSource?
    let ratio: CGFloat

    var body: some View {
        AnimatedImage(image, client: client, maxPixel: 640, playing: true) {
            StillImage(source: source)
        }
        .frame(width: 320, height: min(320 / max(ratio, 0.4), 520))
    }
}

/// A picture's thumbnail, fitted to the space it has.
struct StillImage: View {
    let source: ThumbnailSource?
    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let loaded {
                Image(decorative: loaded, scale: 1).resizable().scaledToFit()
            } else if failed {
                Label("Can't Load Image", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Color.secondary.opacity(0.12).overlay { ProgressView() }
            }
        }
        .task(id: source) {
            guard let source else { return }
            loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels)
            failed = loaded == nil
        }
    }
}

/// The picture as a file, fetched only when the share sheet asks for it.
private struct SharedImage: Transferable {
    let client: KuraClient?
    let image: KuraImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { shared in
            guard let client = shared.client else { throw URLError(.cannotConnectToHost) }
            let data = try await client.file(shared.image)
            let type = shared.image.mimeType.flatMap { UTType(mimeType: $0) } ?? .image
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: type.preferredFilenameExtension.map { "\(shared.image.name).\($0)" } ?? shared.image.name)
            try data.write(to: url)
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}

private struct PickedMovie: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: file)
            return PickedMovie(file: file)
        }
    }
}

