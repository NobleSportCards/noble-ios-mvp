import SwiftUI

enum OnboardingStep: Equatable {
    case welcome
    case signIn
    case interests
    case main
}

struct AppRouter: View {
    @State private var step: OnboardingStep = AppRouter.initialStep()

    private static func initialStep() -> OnboardingStep {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--start-main") { return .main }
        if args.contains("--start-interests") { return .interests }
        if args.contains("--start-signin") { return .signIn }
        return .welcome
    }

    var body: some View {
        ZStack {
            switch self.step {
            case .welcome:
                WelcomeView(
                    onContinue: { self.advance(to: .signIn) },
                    onSignIn: { self.advance(to: .signIn) }
                )
                .transition(.opacity)

            case .signIn:
                SignInView(onSignedIn: { self.advance(to: .interests) })
                    .transition(.opacity)

            case .interests:
                PickInterestsView { _ in self.advance(to: .main) }
                    .transition(.opacity)

            case .main:
                MainView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: self.step)
    }

    private func advance(to next: OnboardingStep) {
        self.step = next
    }
}

#Preview {
    AppRouter()
}
