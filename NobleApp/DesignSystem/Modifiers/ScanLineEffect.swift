import SwiftUI

/// A scanner-style light bar that sweeps top→bottom on a loop. Sibling to
/// `ShimmerEffect`: same overlay + animated-offset + `.plusLighter` + `.clipped()`
/// structure, but vertical and with a bright orange core line plus a soft glow
/// trail. Self-contained (no inputs); the loop dies with the view it decorates.
///
/// Apply AFTER the content's own `clipShape` so the sweep is bounded by the
/// card silhouette.
struct ScanLineEffect: ViewModifier {
    /// Travels from just above the top edge to just below the bottom edge; both
    /// extremes sit off the clipped frame, so the loop's jump-back is invisible
    /// and reads as a brief pause between passes.
    @State private var phase: CGFloat = -0.35

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { geometry in
                    let h = geometry.size.height
                    ZStack {
                        // Soft halo above/below the line — the "beam".
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, Color.nobleOrange.opacity(0.28), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(height: h * 0.42)

                        // Crisp focused core line (brightest in the middle).
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        .clear,
                                        Color.nobleOrange,
                                        Color.nobleYellow,
                                        Color.nobleOrange,
                                        .clear
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(height: 2.5)
                            .shadow(color: Color.nobleOrange.opacity(0.9), radius: 8)
                    }
                    .frame(width: geometry.size.width)
                    .offset(y: self.phase * h)
                    .blendMode(.plusLighter)
                }
            }
            .clipped()
            .onAppear {
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                    self.phase = 1.0
                }
            }
    }
}

#Preview {
    ZStack {
        Color.nobleBlack.ignoresSafeArea()
        Rectangle()
            .fill(Color.nobleSurface)
            .frame(width: 200, height: 280)
            .clipShape(DiagonalCutShape(cut: 18))
            .overlay(DiagonalCutShape(cut: 18).stroke(Color.nobleOrange.opacity(0.35), lineWidth: 1))
            .modifier(ScanLineEffect())
    }
}
