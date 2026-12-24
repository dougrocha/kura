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
                // Fixed system colours, not hierarchical styles: on glass those turn vibrant and lose contrast.
                Text(glyph)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .padding(.horizontal, 4)
                    .frame(minWidth: 20, minHeight: 18)
                    .background(Color(nsColor: .labelColor).opacity(0.1), in: .rect(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .labelColor).opacity(0.14), lineWidth: 0.5) }
            }
        }
    }
}
