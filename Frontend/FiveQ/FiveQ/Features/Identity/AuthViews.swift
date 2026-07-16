import FiveQDesign
import FiveQDomain
import SwiftUI
import UserNotifications

@MainActor
struct AuthFlowView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case register = "Register"
        case signIn = "Sign In"
        var id: Self { self }

        var systemImage: String {
            switch self {
            case .signIn: "person.crop.circle.fill"
            case .register: "person.badge.plus"
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .signIn: "auth.mode.sign-in"
            case .register: "auth.mode.register"
            }
        }
    }

    let session: SessionController
    let callout: SessionController.SignInCallout?
    @State private var mode = Mode.signIn
    @State private var email = ""
    @State private var password = ""
    @State private var showingRecovery = false

    init(
        session: SessionController,
        initialMode: Mode? = nil,
        callout: SessionController.SignInCallout? = nil
    ) {
        self.session = session
        self.callout = callout
        _mode = State(
            initialValue: initialMode ?? Self.mode(after: callout, currentMode: .register)
        )
    }

    static func mode(
        after callout: SessionController.SignInCallout?,
        currentMode: Mode
    ) -> Mode {
        callout == nil ? currentMode : .signIn
    }

    var body: some View {
        ScrollView {
            VStack(spacing: FiveQSpacing.xLarge) {
                authHeader
                credentialPanel
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, FiveQSpacing.large)
            .padding(.top, FiveQSpacing.large)
            .padding(.bottom, FiveQSpacing.xLarge)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .fiveQScreenBackground()
        .onAppear {
            if email.isEmpty { email = session.suggestedEmail }
        }
        .onChange(of: mode) { _, _ in session.clearError() }
        .onChange(of: callout) { _, newCallout in
            mode = Self.mode(after: newCallout, currentMode: mode)
        }
        .sheet(isPresented: $showingRecovery) {
            PasswordRecoveryView(session: session, email: email)
        }
    }

    private var authHeader: some View {
        VStack(spacing: FiveQSpacing.medium) {
            FiveQBrandMark()
        }
    }

    private var credentialPanel: some View {
        VStack(spacing: FiveQSpacing.medium) {
            FiveQChoiceDeck(
                "Account action",
                selection: $mode,
                choices: Mode.allCases.map { option in
                    FiveQChoice(
                        value: option,
                        title: option.rawValue,
                        systemImage: option.systemImage,
                        accessibilityIdentifier: option.accessibilityIdentifier
                    )
                }
            )
            .accessibilityIdentifier("auth.mode")

            if mode == .signIn, let callout {
                FiveQInlineNotice(
                    message: callout.message,
                    systemImage: "checkmark.seal.fill",
                    tint: FiveQColor.success
                )
                .accessibilityIdentifier("auth.success")
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                Text("Email")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FiveQColor.secondary)
                TextField(
                    "Email",
                    text: $email,
                )
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .fiveQInputField()
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                Text("Password")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FiveQColor.secondary)
                SecureField("Password", text: $password)
                    .textContentType(mode == .register ? .newPassword : .password)
                    .fiveQInputField()

                if mode == .register {
                    Label(
                        RegistrationPasswordPolicy.guidance,
                        systemImage: RegistrationPasswordPolicy.isValid(password)
                            ? "checkmark.circle.fill"
                            : "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(
                        password.isEmpty || RegistrationPasswordPolicy.isValid(password)
                            ? FiveQColor.secondary
                            : Color.red
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let error = session.errorMessage {
                FiveQInlineNotice(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red
                )
                .accessibilityIdentifier("auth.error")
            }

            Button {
                Task {
                    if mode == .signIn {
                        await session.signIn(email: email, password: password)
                    } else {
                        await session.signUp(email: email, password: password)
                    }
                }
            } label: {
                Group {
                    if session.isWorking {
                        ProgressView()
                    } else {
                        Text(mode.rawValue).fontWeight(.semibold)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 24)
            }
            .fiveQPrimaryAction()
            .disabled(!isValid || session.isWorking)
            .accessibilityIdentifier("auth.submit")

            VStack(spacing: FiveQSpacing.small) {
                if mode == .signIn {
                    Button("Forgot Password?") { showingRecovery = true }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FiveQColor.action)
                }
            }
        }
        .fiveQCard()
    }

    private var isValid: Bool {
        EmailAddressValidation.isValid(email)
            && (mode == .register
                ? RegistrationPasswordPolicy.isValid(password)
                : !password.isEmpty)
    }
}

@MainActor
struct ConfirmationView: View {
    let session: SessionController
    let email: String
    @State private var code = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    AuthPageIntro(
                        systemImage: "envelope.badge",
                        message: "Enter the confirmation code sent to \(email)."
                    )

                    VStack(spacing: FiveQSpacing.medium) {
                        VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                            Text("Confirmation Code")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FiveQColor.secondary)
                            TextField("6-digit code", text: $code)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .fiveQInputField()
                        }

                        if let error = session.errorMessage {
                            FiveQInlineNotice(
                                message: error,
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .red
                            )
                        }

                        Button("Confirm Email") {
                            Task { await session.confirmSignUp(email: email, code: code) }
                        }
                        .frame(maxWidth: .infinity)
                        .fiveQPrimaryAction()
                        .disabled(code.isEmpty || session.isWorking)

                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            let remaining = session.resendAvailableAt.map {
                                max(0, Int(ceil($0.timeIntervalSince(timeline.date))))
                            } ?? 0
                            Button(remaining > 0 ? "Resend in \(remaining)s" : "Resend Code") {
                                Task { await session.resendConfirmation(email: email) }
                            }
                            .font(.subheadline.weight(.medium))
                            .disabled(session.isWorking || remaining > 0)
                        }
                    }
                    .fiveQCard()
                }
                .frame(maxWidth: 460)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .fiveQScreenBackground()
            .navigationTitle("Confirm Email")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

@MainActor
private struct PasswordRecoveryView: View {
    let session: SessionController
    @State private var email: String
    @State private var code = ""
    @State private var password = ""
    @State private var codeRequested = false
    @Environment(\.dismiss) private var dismiss

    init(session: SessionController, email: String) {
        self.session = session
        _email = State(initialValue: email)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    AuthPageIntro(
                        systemImage: "key.fill",
                        message: codeRequested
                            ? "Enter the verification code from your email and choose a new password."
                            : "We’ll send a verification code to your email address."
                    )

                    VStack(spacing: FiveQSpacing.medium) {
                        VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                            Text("Email")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FiveQColor.secondary)
                            TextField("Email", text: $email)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .fiveQInputField()
                        }

                        if codeRequested {
                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text("Verification Code")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(FiveQColor.secondary)
                                TextField("Verification Code", text: $code)
                                    .textContentType(.oneTimeCode)
                                    .fiveQInputField()
                            }

                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text("New Password")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(FiveQColor.secondary)
                                SecureField("12+ characters", text: $password)
                                    .textContentType(.newPassword)
                                    .fiveQInputField()
                                Text(RegistrationPasswordPolicy.guidance)
                                    .font(.caption)
                                    .foregroundStyle(
                                        password.isEmpty || RegistrationPasswordPolicy.isValid(password)
                                            ? FiveQColor.secondary
                                            : Color.red
                                    )
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if let error = session.errorMessage {
                            FiveQInlineNotice(
                                message: error,
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .red
                            )
                        }

                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            let remaining = codeRequested ? 0 : session.recoveryAvailableAt.map {
                                max(0, Int(ceil($0.timeIntervalSince(timeline.date))))
                            } ?? 0
                            Button(
                                remaining > 0
                                    ? "Send Again in \(remaining)s"
                                    : (codeRequested ? "Set New Password" : "Send Recovery Code")
                            ) {
                                Task {
                                    if codeRequested {
                                        await session.confirmPasswordReset(
                                            email: email,
                                            code: code,
                                            password: password
                                        )
                                        if session.errorMessage == nil { dismiss() }
                                    } else {
                                        await session.beginPasswordReset(email: email)
                                        if session.errorMessage == nil { codeRequested = true }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .fiveQPrimaryAction()
                            .disabled(
                                session.isWorking
                                    || remaining > 0
                                    || !EmailAddressValidation.isValid(email)
                                    || (codeRequested && (
                                        code.isEmpty
                                            || !RegistrationPasswordPolicy.isValid(password)
                                    ))
                            )
                        }
                    }
                    .fiveQCard()
                }
                .frame(maxWidth: 460)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .fiveQScreenBackground()
            .navigationTitle("Password Recovery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

@MainActor
struct OnboardingView: View {
    private enum Step: Equatable {
        case profile
        case people
        case notifications

        var number: Int {
            switch self {
            case .profile: 1
            case .people: 2
            case .notifications: 3
            }
        }

        var previous: Self? {
            switch self {
            case .profile: nil
            case .people: .profile
            case .notifications: .people
            }
        }
    }

    let session: SessionController
    let suggestions: PeopleSuggestionsModel
    let push: PushRegistrationController
    @State private var handle = ""
    @State private var displayName = ""
    @State private var bio = ""
    @State private var avatarJPEGData: Data?
    @State private var step: Step

    init(
        session: SessionController,
        suggestions: PeopleSuggestionsModel,
        push: PushRegistrationController
    ) {
        self.init(
            session: session,
            suggestions: suggestions,
            push: push,
            initialStep: session.onboardingProfile == nil ? .profile : .people
        )
    }

    private init(
        session: SessionController,
        suggestions: PeopleSuggestionsModel,
        push: PushRegistrationController,
        initialStep: Step
    ) {
        self.session = session
        self.suggestions = suggestions
        self.push = push
        _step = State(initialValue: initialStep)
    }

    #if DEBUG
    static func profilePreview(dependencies: AppDependencies) -> Self {
        Self(
            session: SessionController(dependencies: dependencies),
            suggestions: PeopleSuggestionsModel(repository: dependencies.repository),
            push: dependencies.push,
            initialStep: .profile
        )
    }

    static func peoplePreview(dependencies: AppDependencies) -> Self {
        Self(
            session: SessionController(dependencies: dependencies),
            suggestions: PeopleSuggestionsModel(repository: dependencies.repository),
            push: dependencies.push,
            initialStep: .people
        )
    }

    static func notificationsPreview(dependencies: AppDependencies) -> Self {
        Self(
            session: SessionController(dependencies: dependencies),
            suggestions: PeopleSuggestionsModel(repository: dependencies.repository),
            push: dependencies.push,
            initialStep: .notifications
        )
    }
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    progressHeader

                    switch step {
                    case .profile:
                        profileStep
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    case .people:
                        peopleStep
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    case .notifications:
                        notificationsStep
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: 560)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .navigationTitle("Onboarding")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let previousStep = step.previous {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back") {
                            withAnimation(.snappy) { step = previousStep }
                        }
                    }
                }
            }
            .animation(.snappy, value: step)
            .task { await push.restoreIfAuthorized() }
        }
    }

    private var progressHeader: some View {
        HStack(spacing: FiveQSpacing.medium) {
            HStack(spacing: FiveQSpacing.small) {
                ForEach(1 ... 3, id: \.self) { number in
                    Capsule()
                        .fill(number <= step.number ? FiveQColor.action : FiveQColor.divider)
                        .frame(height: 5)
                }
            }

            Text("Step \(step.number) of 3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(FiveQColor.secondary)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.number) of 3")
    }

    private var profileStep: some View {
        VStack(spacing: FiveQSpacing.large) {
            AuthPageIntro(
                systemImage: "person.crop.circle.badge.plus",
                title: "Create Your Profile",
                message: "This will be public for all questions you ask and answer. You can change this later."
            )

            ProfileEditorCard(
                handle: $handle,
                displayName: $displayName,
                bio: $bio,
                avatarJPEGData: $avatarJPEGData,
                avatarURL: nil
            )

            if let error = session.errorMessage {
                FiveQInlineNotice(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: FiveQColor.danger
                )
            }

            Button {
                Task {
                    await session.saveOnboardingProfile(
                        profileInput,
                        avatarJPEGData: avatarJPEGData
                    )
                    if session.onboardingProfile != nil {
                        withAnimation(.snappy) { step = .people }
                    }
                }
            } label: {
                Group {
                    if session.isWorking {
                        ProgressView()
                    } else {
                        Label("Create Profile", systemImage: "arrow.right")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .fiveQPrimaryAction()
            .disabled(!isProfileValid || session.isWorking)
            .accessibilityIdentifier("onboarding.createProfile")
        }
    }

    private var peopleStep: some View {
        VStack(spacing: FiveQSpacing.large) {
            AuthPageIntro(
                systemImage: "person.2.fill",
                title: "Start With Friendly Faces",
                message: "See which of your contacts are already on 5Q. We securely compare hashed contact names to find possible matches."
            )

            PeopleSuggestionsCard(model: suggestions, style: .onboarding)

            if suggestions.canContinueOnboarding {
                Button {
                    withAnimation(.snappy) { step = .notifications }
                } label: {
                    Label("Continue", systemImage: "arrow.right")
                        .frame(maxWidth: .infinity)
                }
                .fiveQPrimaryAction()
                .accessibilityIdentifier("onboarding.continue")
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: suggestions.canContinueOnboarding)
    }

    private var notificationsStep: some View {
        VStack(spacing: FiveQSpacing.large) {
            AuthPageIntro(
                systemImage: "bell.badge.fill",
                title: "Never Miss a Moment",
                message: "Get notified whenever someone asks you a question or answers yours!"
            )

            if let message = push.message {
                FiveQInlineNotice(
                    message: message,
                    systemImage: "bell",
                    tint: FiveQColor.secondary
                )
            }

            switch push.authorizationStatus {
            case .notDetermined:
                Button {
                    Task {
                        await push.requestAuthorization()
                        session.finishOnboarding()
                    }
                } label: {
                    Label("Turn On Notifications", systemImage: "bell.badge")
                        .frame(maxWidth: .infinity)
                }
                .fiveQPrimaryAction()
                .accessibilityIdentifier("onboarding.enableNotifications")

                Button("Not Now") {
                    session.finishOnboarding()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FiveQColor.secondary)
                .accessibilityIdentifier("onboarding.finish")

            case .authorized, .provisional, .ephemeral:
                FiveQInlineNotice(
                    message: "Notifications are on. You’re ready to go.",
                    systemImage: "checkmark.circle.fill",
                    tint: FiveQColor.success
                )

                finishSetupButton

            case .denied:
                FiveQInlineNotice(
                    message: "Notifications are off. You can enable them later in iOS Settings.",
                    systemImage: "bell.slash.fill",
                    tint: FiveQColor.secondary
                )

                finishSetupButton

            @unknown default:
                finishSetupButton
            }
        }
    }

    private var finishSetupButton: some View {
        Button {
            session.finishOnboarding()
        } label: {
            Label("Finish Setup", systemImage: "checkmark")
                .frame(maxWidth: .infinity)
        }
        .fiveQPrimaryAction()
        .accessibilityIdentifier("onboarding.finish")
    }

    private var isProfileValid: Bool {
        ProfileEditorValidation.isHandleValid(handle)
            && ProfileEditorValidation.isDisplayNameValid(displayName)
            && ProfileEditorValidation.isBioValid(bio)
    }

    private var profileInput: ProfileInput {
        let normalizedBio = ProfileEditorValidation.normalized(bio)
        return ProfileInput(
            handle: ProfileEditorValidation.normalized(handle),
            displayName: ProfileEditorValidation.normalized(displayName),
            bio: normalizedBio.isEmpty ? nil : normalizedBio
        )
    }
}

enum RegistrationPasswordPolicy {
    static let minimumLength = 12
    static let guidance = "Password requires 12+ characters with uppercase, lowercase, a number, and a symbol."

    static func isValid(_ password: String) -> Bool {
        guard password.count >= minimumLength else { return false }
        let hasUppercase = password.contains(where: \.isUppercase)
        let hasLowercase = password.contains(where: \.isLowercase)
        let hasNumber = password.contains(where: \.isNumber)
        let hasSymbol = password.unicodeScalars.contains { scalar in
            !CharacterSet.alphanumerics.contains(scalar)
                && !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        return hasUppercase && hasLowercase && hasNumber && hasSymbol
    }
}

enum EmailAddressValidation {
    static func isValid(_ candidate: String) -> Bool {
        let email = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.contains(where: \.isWhitespace) else { return false }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domainParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return domainParts.count >= 2 && domainParts.allSatisfy { !$0.isEmpty }
    }
}

private struct AuthPageIntro: View {
    let systemImage: String
    let title: String?
    let message: String

    init(systemImage: String, title: String? = nil, message: String) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
    }

    var body: some View {
        VStack(spacing: FiveQSpacing.medium) {
            Image(systemName: systemImage)
                .font(.title2.weight(.semibold))
                .foregroundStyle(FiveQColor.action)
                .frame(width: 52, height: 52)
                .background(FiveQColor.wash, in: .circle)
            VStack(spacing: FiveQSpacing.small) {
                if let title {
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(FiveQColor.ink)
                }
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(FiveQColor.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, FiveQSpacing.medium)
    }
}

#if DEBUG
#Preview("Onboarding People") {
    let dependencies = try! AppDependencies.mock(includeCurrentProfile: false)
    OnboardingView.peoplePreview(dependencies: dependencies)
}
#endif
