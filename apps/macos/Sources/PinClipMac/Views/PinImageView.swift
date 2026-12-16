import AppKit
import SwiftUI

struct PinImageView: View {
    let image: NSImage
    let onClose: () -> Void

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.25), lineWidth: 1)
            )
            .onTapGesture(count: 2) {
                onClose()
            }
    }
}
