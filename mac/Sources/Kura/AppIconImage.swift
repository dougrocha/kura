import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AppIconImage: View {
    var size: CGFloat

    var body: some View {
        #if os(macOS)
        // A Mac icon carries its own shape and margin.
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        #else
        Group {
            if let icon = Self.icon {
                Image(uiImage: icon).resizable().interpolation(.high)
            } else {
                Color.accentColor.overlay {
                    Image(systemName: "photo.stack")
                        .font(.system(size: size * 0.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .accessibilityHidden(true)
        #endif
    }

    #if !os(macOS)
    /// The PNG Xcode writes into the bundle. `UIImage(named:)` on the icon's
    /// asset name throws when the icon comes from an Icon Composer file.
    @MainActor private static let icon: UIImage? = ["AppIcon60x60@2x", "AppIcon76x76@2x~ipad"].lazy
        .compactMap { Bundle.main.path(forResource: $0, ofType: "png").flatMap(UIImage.init(contentsOfFile:)) }
        .first
    #endif
}
