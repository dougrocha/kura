import SwiftUI

struct Keycap: View {
    let glyphs: [String]

    init(_ glyphs: [String]) {
        self.glyphs = glyphs
    }

    init(_ glyph: String) {
        glyphs = [glyph]
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(glyphs.enumerated()), id: \.offset) { _, glyph in
                Text(glyph)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 20, minHeight: 18)
                    .background(.primary.opacity(0.08), in: .rect(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).stroke(.primary.opacity(0.15), lineWidth: 0.5) }
            }
        }
    }
}
