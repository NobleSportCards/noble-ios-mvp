import SwiftUI
import UIKit

/// `.failed` state for `IdentifyCardView` — one tailored screen per error type
/// (icon + headline + message + the right actions). TRY AGAIN is offered ONLY
/// where a retry can actually help (credit discipline: never auto-retry, and
/// don't invite a retry that cannot succeed). Manual entry is always available.
struct IdentifyErrorView: View {
    let error: IdentificationError
    let onRetry: () -> Void
    let onManual: () -> Void

    var body: some View {
        let presentation = ErrorPresentation(error)
        VStack(spacing: Spacing.l) {
            Image(systemName: presentation.icon)
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(presentation.iconColor)

            DisplayText(presentation.headline, size: 40, color: .white)

            Text(presentation.message)
                .font(.inter(15, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Spacing.xl)

            if let hint = presentation.devHint {
                Text(hint)
                    .font(.mono(11))
                    .foregroundStyle(Color.nobleMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Spacing.xl)
            }

            if presentation.showRetry {
                Button(action: self.onRetry) {
                    Text("TRY AGAIN")
                        .font(.inter(14, weight: .black))
                        .tracking(1.5)
                        .foregroundStyle(Color.nobleBlack)
                        .padding(.horizontal, Spacing.xl)
                        .padding(.vertical, Spacing.m)
                        .background(Color.nobleOrange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button(action: self.onManual) {
                Text("Enter details manually")
                    .font(.inter(14, weight: .bold))
                    .underline()
                    .foregroundStyle(Color.nobleMuted)
            }
            .buttonStyle(.plain)
        }
        .onAppear { UINotificationFeedbackGenerator().notificationOccurred(.error) }
    }
}

/// Maps each `IdentificationError` to its presentation, so the view stays dumb
/// and the per-case rules (which icon, whether a retry can help) live in one
/// readable place.
private struct ErrorPresentation {
    let icon: String
    let iconColor: Color
    let headline: String
    let message: String
    let showRetry: Bool
    let devHint: String?

    init(_ error: IdentificationError) {
        self.message = error.errorDescription ?? "Something went wrong."
        switch error {
        case .noMatch:
            self.icon = "questionmark.circle"
            self.iconColor = .nobleYellow
            self.headline = "NO MATCH"
            self.showRetry = false // a retry on the same image won't help
            self.devHint = nil
        case .badImage:
            self.icon = "photo.badge.exclamationmark"
            self.iconColor = .nobleOrange
            self.headline = "BAD IMAGE"
            self.showRetry = true
            self.devHint = nil
        case .network:
            self.icon = "wifi.exclamationmark"
            self.iconColor = .nobleOrange
            self.headline = "CONNECTION"
            self.showRetry = true
            self.devHint = nil
        case .server:
            self.icon = "exclamationmark.icloud"
            self.iconColor = .nobleOrange
            self.headline = "SERVICE ERROR"
            self.showRetry = true
            self.devHint = nil
        case .quotaExceeded:
            self.icon = "creditcard.trianglebadge.exclamationmark"
            self.iconColor = .nobleOrange
            self.headline = "OUT OF CREDITS"
            self.showRetry = false // won't succeed until the plan is topped up
            self.devHint = nil
        case .authFailed:
            self.icon = "lock.slash"
            self.iconColor = .nobleOrange
            self.headline = "ID UNAVAILABLE"
            self.showRetry = false // a 401 here isn't fixed by retrying
            self.devHint = "401 = token valid but the Collectibles Recognition service/plan is inactive (or out of credits). Check app.ximilar.com → My Plan."
        case .notConfigured:
            self.icon = "wrench.and.screwdriver"
            self.iconColor = .nobleMuted
            self.headline = "NOT CONFIGURED"
            self.showRetry = false
            self.devHint = "Add XIMILAR_API_KEY to Config/Secrets.xcconfig and rebuild."
        }
    }
}
