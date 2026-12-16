import SwiftUI
import UIKit

/// iPadn's flat dark app icon, so the Lock Screen and Dynamic Island show what started
/// the pairing or download. Embedded as data: the extension has no asset catalog.
enum AppMark {
    static let image: UIImage? = Data(base64Encoded: [
        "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",
        "RK5CYII="
    ].joined()).flatMap(UIImage.init(data:))
}

/// The app icon with the system's rounded corners.
struct AppMarkView: View {
    var size: CGFloat
    var body: some View {
        Group {
            if let image = AppMark.image {
                Image(uiImage: image).resizable().interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).fill(.gray)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .accessibilityLabel("iPadn")
    }
}
