import SwiftUI

struct CountdownChip: View {
    let initialMs: Int
    var urgent: Bool = false

    @State private var ms: Int
    @State private var pulse: Bool = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(initialMs: Int, urgent: Bool = false) {
        self.initialMs = initialMs
        self.urgent = urgent
        self._ms = State(initialValue: initialMs)
    }

    private var formatted: String {
        let h = self.ms / 3_600_000
        let m = (ms % 3_600_000) / 60000
        let s = (ms % 60000) / 1000
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%d:%02d", m, s)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(self.urgent ? Color.white : Color.nobleSuccess)
                .frame(width: 7, height: 7)
                .scaleEffect(self.pulse ? 0.55 : 1.0)
                .opacity(self.pulse ? 0.45 : 1.0)
                .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: self.pulse)

            Text(self.formatted)
                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(self.urgent ? Color.nobleLive : Color.nobleBlack)
                .overlay(
                    Capsule()
                        .strokeBorder(self.urgent ? Color.nobleLive : Color.nobleBorder, lineWidth: 1.5)
                )
        )
        .onAppear { self.pulse = true }
        .onReceive(self.timer) { _ in
            self.ms = max(0, self.ms - 1000)
        }
    }
}

#Preview {
    HStack(spacing: 12) {
        CountdownChip(initialMs: 47 * 60000 + 22000)
        CountdownChip(initialMs: 32000, urgent: true)
    }
    .padding()
    .background(Color.nobleBlack)
}
