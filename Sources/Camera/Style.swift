import SwiftUI

/// The floating-glass look shared by every page.
extension View {
    /// Liquid Glass where the system has it, a dark blur on older versions.
    @ViewBuilder func floatingPanel<S: Shape>(in shape: S) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }

    /// Small floating control. Pass a width for icon-only buttons.
    @ViewBuilder func pill(width: CGFloat? = nil, tint: Color? = nil) -> some View {
        let label = font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, width == nil ? 14 : 0)
            .frame(width: width, height: 38)
            .contentShape(Capsule())
        if let tint {
            label.background(tint, in: Capsule())
        } else {
            label.floatingPanel(in: Capsule())
        }
    }

    /// Space always takes a photo, so buttons must never hold keyboard focus.
    func iconButton(_ label: String) -> some View {
        focusable(false).help(label).accessibilityLabel(label)
    }
}
