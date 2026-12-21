import CoreImage.CIFilterBuiltins
import SwiftUI

struct ScannedCode: Equatable {
    let link: String
    let center: CGPoint
    let side: CGFloat
    let angle: Angle
}

struct PairedDevice: Equatable {
    let name: String
    let symbol: String

    init(_ device: DeviceIdentity, label: DeviceLabel) {
        name = label.name ?? device.name
        symbol = label.icon ?? DeviceRow.symbol(for: name)
    }
}

enum Reveal: Int, Comparable {
    case hidden, seen, lifted, pictures, stack, fan

    static func < (a: Reveal, b: Reveal) -> Bool { a.rawValue < b.rawValue }
}

enum QRCode {
    static func image(of text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let image = filter.outputImage, let drawn = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: drawn)
    }
}

struct CodeTiles: View {
    static let pictureCount = 8
    private static let codeSide: CGFloat = 141
    private static let slots = [3, 0, 4, 1, nil, 2, 5, 6, 7]

    let reveal: Reveal
    let pictures: [UIImage]
    let symbol: String?
    private let code: ScannedCode?
    @State private var drawing: UIImage?

    init(code: ScannedCode?, reveal: Reveal, pictures: [UIImage], symbol: String?) {
        self.code = code
        self.reveal = reveal
        self.pictures = pictures
        self.symbol = symbol
        _drawing = State(initialValue: code.flatMap { QRCode.image(of: $0.link) })
    }

    var body: some View {
        GeometryReader { geometry in
            let middle = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let start = reveal == .seen ? code : nil
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.white)
                    .frame(width: 161, height: 161)
                    .opacity(reveal < .pictures ? 1 : 0)
                    .animation(.linear(duration: 0.08), value: reveal < .pictures)
                ForEach(0..<9, id: \.self) { tile($0) }
            }
            .scaleEffect(start.map { $0.side / Self.codeSide } ?? 1)
            .rotationEffect(start?.angle ?? .zero)
            .position(start?.center ?? middle)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func tile(_ index: Int) -> some View {
        let side: Double = index == 3 ? -1 : index == 5 ? 1 : 0
        let inFan = index == 1 || (index == 3 && pictures.count > 1) || (index == 5 && pictures.count > 2)
        let spot = self.spot(index, side: side)
        return Tile(index: index, code: drawing, picture: picture(index), symbol: symbol,
                    flipped: reveal >= .pictures, framed: reveal >= .stack)
            .scaleEffect(spot.scale)
            .rotationEffect(.degrees(spot.angle))
            .offset(x: spot.x, y: spot.y)
            .opacity(reveal == .fan && !inFan ? 0 : 1)
            .zIndex(index == 1 ? 2 : inFan ? 1 : 0)
    }

    private func picture(_ index: Int) -> UIImage? {
        guard let slot = Self.slots[index], !pictures.isEmpty else { return nil }
        return pictures[slot % pictures.count]
    }

    private func spot(_ index: Int, side: Double) -> (x: CGFloat, y: CGFloat, scale: CGFloat, angle: Double) {
        switch reveal {
        case .hidden, .seen, .lifted, .pictures:
            let step: CGFloat = reveal == .pictures ? 60 : Tile.side
            return (CGFloat(index % 3 - 1) * step, CGFloat(index / 3 - 1) * step, 1, 0)
        case .stack:
            return (side * 5, index == 1 ? -5 : 2, 1.25, side * 4)
        case .fan:
            let full = Tile.full / Tile.side
            return side == 0 ? (0, -5, full, 0) : (side * 62, 7, full * 0.85, side * 14)
        }
    }
}

private struct Tile: View {
    static let side: CGFloat = 54
    static let full: CGFloat = 90
    let index: Int
    let code: UIImage?
    let picture: UIImage?
    let symbol: String?
    let flipped: Bool
    let framed: Bool

    var body: some View {
        let delay = [0, 1, 2, 7, 9, 3, 6, 5, 4][index] * 0.05
        let swap = SwiftUI.Animation.linear(duration: 0.01).delay(delay + 0.14)
        ZStack {
            codePiece
                .rotation3DEffect(.degrees(flipped ? 88 : 0), axis: (x: 0, y: 1, z: 0))
                .animation(.easeIn(duration: 0.14).delay(delay), value: flipped)
                .opacity(flipped ? 0 : 1)
                .animation(swap, value: flipped)
            face
                .scaleEffect(Self.side / Self.full)
                .rotation3DEffect(.degrees(flipped ? 0 : -88), axis: (x: 0, y: 1, z: 0))
                .animation(.spring(duration: 0.4, bounce: 0.35).delay(delay + 0.14), value: flipped)
                .opacity(flipped ? 1 : 0)
                .animation(swap, value: flipped)
        }
        .frame(width: Self.side, height: Self.side)
    }

    @ViewBuilder private var codePiece: some View {
        if let code {
            Image(uiImage: code)
                .interpolation(.none)
                .resizable()
                .frame(width: 141, height: 141)
                .frame(width: Self.side * 3, height: Self.side * 3)
                .background(.white, in: .rect(cornerRadius: 12))
                .offset(x: CGFloat(1 - index % 3) * Self.side, y: CGFloat(1 - index / 3) * Self.side)
                .frame(width: Self.side, height: Self.side)
                .clipped()
        }
    }

    private var face: some View {
        ZStack {
            if let picture {
                Color.white
                Image(uiImage: picture).resizable().scaledToFill()
            } else {
                Color.primary
                Image(systemName: symbol ?? "desktopcomputer")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(Color(.systemBackground))
            }
        }
        .frame(width: Self.full, height: Self.full)
        .clipShape(.rect(cornerRadius: framed ? 14 : 20))
        .background {
            RoundedRectangle(cornerRadius: 17)
                .fill(.white)
                .padding(-3)
                .shadow(color: .black.opacity(0.17), radius: 6, y: 4)
                .opacity(framed ? 1 : 0)
        }
    }
}
