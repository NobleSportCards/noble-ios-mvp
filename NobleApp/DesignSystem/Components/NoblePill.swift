import SwiftUI

struct NoblePill: View {
    enum Style {
        case filledOrange
        case filledYellow
        case filledGreen
        case filledLive
        case outlined
    }

    let text: String
    let style: Style
    let size: CGFloat

    init(_ text: String, style: Style = .filledOrange, size: CGFloat = 11) {
        self.text = text
        self.style = style
        self.size = size
    }

    var body: some View {
        Text(self.text)
            .font(.inter(self.size, weight: .black))
            .tracking(1.5)
            .textCase(.uppercase)
            .foregroundStyle(self.foreground)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, 4)
            .background(self.background)
            .overlay(self.border)
            .clipShape(Capsule())
    }

    private var foreground: Color {
        switch self.style {
        case .filledOrange, .filledYellow, .filledGreen: .nobleBlack
        case .filledLive, .outlined: .white
        }
    }

    private var background: Color {
        switch self.style {
        case .filledOrange: .nobleOrange
        case .filledYellow: .nobleYellow
        case .filledGreen: .nobleSuccess
        case .filledLive: .nobleLive
        case .outlined: .clear
        }
    }

    @ViewBuilder
    private var border: some View {
        if self.style == .outlined {
            Capsule().strokeBorder(Color.white, lineWidth: 1)
        }
    }
}

#Preview {
    VStack(spacing: 12) {
        NoblePill("PSA 9", style: .filledOrange)
        NoblePill("ROOKIE", style: .filledYellow)
        NoblePill("FOR SALE · $4,200", style: .filledYellow)
        NoblePill("LIVE NOW", style: .filledLive)
        NoblePill("MINT", style: .outlined)
        NoblePill("✓ LIGHTING", style: .filledGreen, size: 9)
    }
    .padding(Spacing.xl)
    .background(Color.nobleBlack)
}
