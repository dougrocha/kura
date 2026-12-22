import AppKit
import SwiftUI

@MainActor
@Observable
final class PictureFlights {
    struct Flight: Identifiable {
        let id = UUID()
        let hash: String
        let start: CGRect
        let end: CGRect
        let opening: Bool
    }

    struct Shown: Equatable {
        let hash: String
        let frame: CGRect
    }

    private(set) var flights: [Flight] = []
    private(set) var arriving: String?
    @ObservationIgnored fileprivate var rows: [String: Weak] = [:]
    @ObservationIgnored fileprivate var stage = Weak()
    @ObservationIgnored private var shown: Shown?
    @ObservationIgnored private var previous: Shown?

    fileprivate struct Weak {
        weak var view: NSView?
    }

    func move(from old: String?, to new: String?) {
        flights = []
        arriving = nil
        guard NSApp.currentEvent.map({ [.leftMouseDown, .leftMouseUp].contains($0.type) }) == true,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else { return }
        if let old, let picture = [shown, previous].compactMap(\.self).first(where: { $0.hash == old }), let row = row(old) {
            flights.append(Flight(hash: old, start: picture.frame, end: row, opening: false))
        }
        guard let new, row(new) != nil else { return }
        arriving = new
        open()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if arriving == new, !flights.contains(where: \.opening) { arriving = nil }
        }
    }

    func show(_ picture: Shown?) {
        guard let picture else { return }
        if picture.hash != shown?.hash { previous = shown }
        shown = picture
        open()
    }

    private func open() {
        guard let shown, shown.hash == arriving, !flights.contains(where: \.opening), let row = row(shown.hash) else { return }
        flights.append(Flight(hash: shown.hash, start: row, end: shown.frame, opening: true))
    }

    func land(_ flight: Flight) {
        if flight.opening, arriving == flight.hash { arriving = nil }
        flights.removeAll { $0.id == flight.id }
    }

    private func row(_ hash: String) -> CGRect? {
        guard let view = rows[hash]?.view, let stage = stage.view, view.window != nil, view.window === stage.window,
            !view.visibleRect.isEmpty
        else { return nil }
        return view.convert(view.bounds, to: stage)
    }
}

struct RowMarker: NSViewRepresentable {
    let flights: PictureFlights
    let hash: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        flights.rows[hash] = PictureFlights.Weak(view: view)
    }
}

private struct StageMarker: NSViewRepresentable {
    final class Flipped: NSView {
        override var isFlipped: Bool { true }
    }

    let flights: PictureFlights

    func makeNSView(context: Context) -> Flipped { Flipped() }

    func updateNSView(_ view: Flipped, context: Context) {
        flights.stage = PictureFlights.Weak(view: view)
    }
}

struct FlightStage: View {
    @Environment(LibraryModel.self) private var library
    let flights: PictureFlights

    var body: some View {
        ZStack(alignment: .topLeading) {
            StageMarker(flights: flights)
            ForEach(flights.flights) { flight in
                if let image = library.image(hash: flight.hash) {
                    FlyingPicture(flight: flight, image: image) { flights.land(flight) }
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct FlyingPicture: View {
    let flight: PictureFlights.Flight
    let image: KuraImage
    let landed: () -> Void
    @State private var flown = false

    private static let rowCorner: CGFloat = 8

    var body: some View {
        let frame = flown ? flight.end : flight.start
        Picture(image: image, fill: true)
            .frame(width: frame.width, height: frame.height)
            .clipShape(.rect(cornerRadius: flown == flight.opening ? Box.corner : Self.rowCorner, style: .continuous))
            .offset(x: frame.minX, y: frame.minY)
            .onAppear {
                withAnimation(.spring(duration: flight.opening ? 0.42 : 0.34, bounce: flight.opening ? 0.12 : 0)) {
                    flown = true
                } completion: {
                    landed()
                }
            }
    }
}
