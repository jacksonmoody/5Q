import Contacts
import FiveQDesign
import FiveQDomain
import SwiftUI
import UserNotifications

// Disable system-generated passwords only for the simulator fixture so the
// automated tests can re-enter the same password after confirmation.
private var registrationContentType: UITextContentType {
    #if DEBUG && targetEnvironment(simulator)
    if ProcessInfo.processInfo.arguments.contains("-fiveq-ui-tests") { return .password }
    #endif
    return .newPassword
}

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
    @FocusState private var focusedField: Field?

    private enum Field { case email, password }

    init(
        session: SessionController,
        initialMode: Mode? = nil,
        callout: SessionController.SignInCallout? = nil
    ) {
        self.session = session
        self.callout = callout
        let startMode: Mode = session.pendingConfirmationEmail == nil ? .register : .signIn
        _mode = State(initialValue: initialMode ?? Self.mode(after: callout, currentMode: startMode))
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
                FiveQBrandMark()
                    .accessibilityLabel("5Q")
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
        .navigationBarBackButtonHidden(session.isWorking)
        .onAppear {
            if email.isEmpty { email = session.suggestedEmail }
        }
        .onChange(of: mode) { _, _ in
            focusedField = nil
            session.clearError()
        }
        .onChange(of: callout) { _, newCallout in
            mode = Self.mode(after: newCallout, currentMode: mode)
        }
        .sheet(isPresented: $showingRecovery, onDismiss: { session.clearError() }) {
            PasswordRecoveryView(session: session, email: email) {
                email = session.suggestedEmail
                password = ""
                mode = .signIn
            }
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

            if mode == .signIn, let callout,
               SessionController.normalizedEmail(email) == session.suggestedEmail,
               session.errorMessage == nil {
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
                TextField("Email", text: $email, prompt: Text("name@example.com"))
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .email)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .password }
                    .fiveQInputField()
                    .accessibilityIdentifier("auth.email")
                EmailLengthWarning(email: email)
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                Text("Password")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FiveQColor.secondary)
                SecureField("Password", text: $password)
                    .textContentType(mode == .register ? registrationContentType : .password)
                    .focused($focusedField, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(submit)
                    .fiveQInputField()
                    .accessibilityIdentifier("auth.password")

                if mode == .register {
                    PasswordGuidance(password: password)
                }
            }

            if let error = session.errorMessage {
                FiveQInlineNotice(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: FiveQColor.danger
                )
                .accessibilityIdentifier("auth.error")
            }

            Button(action: submit) {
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

            if let pending = session.pendingConfirmationEmail,
               SessionController.normalizedEmail(email) == pending {
                Button("Enter Confirmation Code") {
                    focusedField = nil
                    session.showConfirmation(email: pending)
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .accessibilityIdentifier("auth.resumeConfirmation")
            }

            if mode == .signIn {
                Button("Forgot Password?") {
                    focusedField = nil
                    session.clearError()
                    showingRecovery = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(FiveQColor.action)
                .frame(minHeight: 44)
                .accessibilityIdentifier("auth.forgotPassword")
            }
        }
        .disabled(session.isWorking)
        .fiveQCard()
    }

    private func submit() {
        guard isValid, !session.isWorking else { return }
        focusedField = nil
        Task {
            if mode == .signIn {
                await session.signIn(email: email, password: password)
            } else {
                await session.signUp(email: email, password: password)
            }
        }
    }

    private var isValid: Bool {
        EmailAddressValidation.isValid(email)
            && (mode == .register
                ? RegistrationPasswordPolicy.isValid(password)
                : !password.isEmpty)
    }
}

private struct EmailLengthWarning: View {
    let email: String

    var body: some View {
        if EmailAddressValidation.isTooLong(email) {
            Text("Use an email address with at most \(EmailAddressValidation.maximumLength) characters.")
                .font(.caption)
                .foregroundStyle(FiveQColor.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PasswordGuidance: View {
    let password: String

    var body: some View {
        let valid = RegistrationPasswordPolicy.isValid(password)
        Label(
            valid ? "Password meets all requirements." : RegistrationPasswordPolicy.guidance(for: password),
            systemImage: valid ? "checkmark.circle.fill" : "info.circle"
        )
        .font(.caption)
        .foregroundStyle(valid ? FiveQColor.success : FiveQColor.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct VerificationCodeField: View {
    @Binding var code: String
    let identifier: String

    // Preserve leading zeroes and allow grouped codes pasted from an email.
    static func normalized(_ input: String) -> String {
        input.filter { !$0.isWhitespace && $0 != "-" && $0 != "‑" && $0 != "–" }
    }

    static func isValid(_ code: String) -> Bool {
        code.count == 6 && code.allSatisfy { $0.isASCII && $0.isNumber }
    }

    var body: some View {
        VStack(spacing: FiveQSpacing.small) {
            TextField("6-digit code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .autocorrectionDisabled()
                .font(.title3.monospacedDigit().weight(.medium))
                .multilineTextAlignment(.center)
                .fiveQInputField()
                .accessibilityIdentifier(identifier)
                .onChange(of: code) { _, input in code = Self.normalized(input) }
            if code.count > 6 || !code.allSatisfy({ $0.isASCII && $0.isNumber }) {
                Text("Enter just the six digits from your email.")
                    .font(.caption)
                    .foregroundStyle(FiveQColor.danger)
            }
        }
    }
}

private struct ResendCodeButton: View {
    let availableAt: Date?
    let action: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let remaining = availableAt.map {
                max(0, Int(ceil($0.timeIntervalSince(timeline.date))))
            } ?? 0
            Button(remaining > 0 ? "Resend in \(remaining)s" : "Resend Code", action: action)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(remaining > 0)
        }
    }
}

private struct CodeRequestNotice: View {
    let error: String?
    let resent: Bool

    var body: some View {
        if let error {
            FiveQInlineNotice(
                message: error,
                systemImage: "exclamationmark.triangle.fill",
                tint: FiveQColor.danger
            )
        } else if resent {
            FiveQInlineNotice(
                message: "New code sent. Use the most recent email.",
                systemImage: "checkmark.circle.fill",
                tint: FiveQColor.success
            )
        }
    }
}

@MainActor
struct ConfirmationView: View {
    let session: SessionController
    let email: String
    @State private var code = ""
    @State private var resent = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    AuthPageIntro(
                        systemImage: "envelope.badge",
                        title: "Check Your Email",
                        message: "Enter the 6-digit code for \(email)."
                    )

                    VStack(spacing: FiveQSpacing.medium) {
                        VerificationCodeField(code: $code, identifier: "confirmation.code")

                        CodeRequestNotice(error: session.errorMessage, resent: resent)

                        Button {
                            Task { await session.confirmSignUp(email: email, code: code) }
                        } label: {
                            Text("Confirm Email").frame(maxWidth: .infinity)
                        }
                        .fiveQPrimaryAction()
                        .disabled(!VerificationCodeField.isValid(code))
                        .accessibilityIdentifier("confirmation.submit")

                        ResendCodeButton(availableAt: session.resendAvailableAt) {
                            Task {
                                if await session.resendConfirmation(email: email) {
                                    code = ""
                                    resent = true
                                }
                            }
                        }
                        .accessibilityIdentifier("confirmation.resend")
                    }
                    .fiveQCard()
                    .disabled(session.isWorking)
                }
                .frame(maxWidth: 460)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .navigationTitle("Confirm Email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back") { session.cancelConfirmation() }
                        .disabled(session.isWorking)
                        .accessibilityIdentifier("confirmation.cancel")
                }
                if session.isWorking {
                    ToolbarItem(placement: .topBarTrailing) { ProgressView() }
                }
            }
        }
    }
}

@MainActor
private struct PasswordRecoveryView: View {
    let session: SessionController
    let didReset: () -> Void
    @State private var email: String
    @State private var code = ""
    @State private var password = ""
    @State private var codeRequested: Bool
    @State private var resent = false
    @Environment(\.dismiss) private var dismiss

    init(session: SessionController, email: String, didReset: @escaping () -> Void) {
        self.session = session
        self.didReset = didReset
        let address = email.isEmpty ? session.recoveryEmail ?? "" : SessionController.normalizedEmail(email)
        _email = State(initialValue: address)
        _codeRequested = State(initialValue: session.recoveryEmail == address)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: FiveQSpacing.large) {
                    AuthPageIntro(
                        systemImage: "key.fill",
                        title: codeRequested ? "Choose a New Password" : "Reset Your Password",
                        message: codeRequested
                            ? "If there’s an account for \(email), enter the 6-digit code from your email."
                            : "Enter the email address you use for 5Q. We’ll send you a recovery code."
                    )

                    VStack(spacing: FiveQSpacing.medium) {
                        if codeRequested {
                            VerificationCodeField(code: $code, identifier: "recovery.code")
                            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                                Text("New Password")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(FiveQColor.secondary)
                                SecureField("New password", text: $password)
                                    .textContentType(registrationContentType)
                                    .fiveQInputField()
                                    .accessibilityIdentifier("recovery.password")
                                PasswordGuidance(password: password)
                            }
                        } else {
                            TextField("Email", text: $email, prompt: Text("name@example.com"))
                                .textContentType(.emailAddress)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .fiveQInputField()
                                .accessibilityIdentifier("recovery.email")
                            EmailLengthWarning(email: email)
                        }

                        CodeRequestNotice(error: session.errorMessage, resent: resent)

                        if codeRequested {
                            resetButton
                            ResendCodeButton(availableAt: session.recoveryAvailableAt) {
                                requestCode(resending: true)
                            }
                            .accessibilityIdentifier("recovery.resend")
                        } else {
                            Button {
                                requestCode(resending: false)
                            } label: {
                                Text(session.recoveryEmail == SessionController.normalizedEmail(email)
                                     ? "Enter Recovery Code" : "Send Recovery Code")
                                    .frame(maxWidth: .infinity)
                            }
                            .fiveQPrimaryAction()
                            .disabled(!EmailAddressValidation.isValid(email))
                            .accessibilityIdentifier("recovery.send")
                        }
                    }
                    .fiveQCard()

                    if codeRequested {
                        Button("Use a Different Email") {
                            session.clearError()
                            code = ""
                            password = ""
                            codeRequested = false
                            resent = false
                        }
                        .font(.subheadline.weight(.medium))
                        .accessibilityIdentifier("recovery.changeEmail")
                    }
                }
                .disabled(session.isWorking)
                .frame(maxWidth: 460)
                .padding(FiveQSpacing.large)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .fiveQScreenBackground()
            .navigationTitle("Password Recovery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(session.isWorking)
                }
                if session.isWorking {
                    ToolbarItem(placement: .topBarTrailing) { ProgressView() }
                }
            }
        }
        .fiveQHorizontalControls()
        .interactiveDismissDisabled(session.isWorking)
    }

    private var resetButton: some View {
        Button {
            Task {
                if await session.confirmPasswordReset(email: email, code: code, password: password) {
                    didReset()
                    dismiss()
                }
            }
        } label: {
            Text("Set New Password").frame(maxWidth: .infinity)
        }
        .fiveQPrimaryAction()
        .disabled(!VerificationCodeField.isValid(code) || !RegistrationPasswordPolicy.isValid(password))
        .accessibilityIdentifier("recovery.submit")
    }

    private func requestCode(resending: Bool) {
        email = SessionController.normalizedEmail(email)
        if !resending, email == session.recoveryEmail {
            session.clearError()
            codeRequested = true
            return
        }
        Task {
            if await session.beginPasswordReset(email: email) {
                code = ""
                codeRequested = true
                resent = resending
            }
        }
    }
}

@MainActor
struct OnboardingView: View {
    private enum Step: Hashable {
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
    @State private var isLoadingPhoto = false
    @State private var removePhoto = false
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
        _handle = State(initialValue: session.onboardingProfile?.handle ?? "")
        _displayName = State(initialValue: session.onboardingProfile?.displayName ?? "")
        _bio = State(initialValue: session.onboardingProfile?.bio ?? "")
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
            GeometryReader { viewport in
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
                    .frame(
                        maxWidth: .infinity,
                        minHeight: step == .people ? viewport.size.height : nil,
                        alignment: .top
                    )
                }
                .id(step)
                .scrollDismissesKeyboard(.interactively)
            }
            .fiveQScreenBackground()
            .navigationTitle("Set Up 5Q")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let previousStep = step.previous {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back") {
                            withAnimation(.snappy) { step = previousStep }
                        }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Sign Out") {
                            Task {
                                suggestions.reset()
                                await session.signOut()
                            }
                        }
                        .disabled(session.isWorking)
                        .accessibilityIdentifier("onboarding.signOut")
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
                title: "Create Your Profile"
            )

            ProfileEditorCard(
                handle: $handle,
                displayName: $displayName,
                bio: $bio,
                avatarJPEGData: $avatarJPEGData,
                isLoadingPhoto: $isLoadingPhoto,
                avatarURL: removePhoto ? nil : session.onboardingProfile?.avatarURL,
                onRemovePhoto: { removePhoto = true }
            )
            .disabled(session.isWorking)

            if let error = session.errorMessage {
                FiveQInlineNotice(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: FiveQColor.danger
                )
            }

            Button {
                Task {
                    if await session.saveOnboardingProfile(
                        profileInput,
                        avatarJPEGData: avatarJPEGData
                    ) {
                        avatarJPEGData = nil
                        removePhoto = false
                        withAnimation(.snappy) { step = .people }
                    }
                }
            } label: {
                Group {
                    if session.isWorking {
                        ProgressView()
                    } else {
                        Label(
                            session.onboardingProfile == nil ? "Create Profile" : "Save and Continue",
                            systemImage: "arrow.right"
                        )
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .fiveQPrimaryAction()
            .disabled(!isProfileValid || session.isWorking || isLoadingPhoto)
            .accessibilityIdentifier("onboarding.createProfile")
        }
    }

    private var peopleStep: some View {
        VStack(spacing: FiveQSpacing.small) {
            if suggestions.authorizationStatus == .notDetermined { Spacer(minLength: 0) }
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
            } else if suggestions.authorizationStatus == .notDetermined {
                Button("Not Now") {
                    withAnimation(.snappy) { step = .notifications }
                }
                .font(.body.weight(.medium))
                .foregroundStyle(FiveQColor.secondary)
                .frame(minHeight: 44)
                .accessibilityIdentifier("onboarding.skipContacts")
                Spacer(minLength: 0)
            }
        }
        .animation(.snappy, value: suggestions.canContinueOnboarding)
    }

    private var notificationsStep: some View {
        VStack(spacing: FiveQSpacing.large) {
            AuthPageIntro(
                systemImage: "bell.badge.fill",
                title: "Stay in the Loop",
                message: "Get notified when someone asks you a question or answers yours."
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
                    message: "This iPhone allows notifications from 5Q.",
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
            avatarURL: removePhoto ? nil : session.onboardingProfile?.avatarURL,
            removeAvatar: removePhoto && session.onboardingProfile?.avatarURL != nil && avatarJPEGData == nil,
            bio: normalizedBio.isEmpty ? nil : normalizedBio
        )
    }
}

enum RegistrationPasswordPolicy {
    static let minimumLength = 12
    static let maximumLength = 256

    static func guidance(for password: String) -> String {
        if hasOuterWhitespace(password) {
            return "Remove spaces at the beginning or end of your password."
        }
        return "Use \(minimumLength)–\(maximumLength) characters with uppercase and lowercase letters, a number, and a symbol."
    }

    // Cognito permits spaces inside a passphrase. Never trim a password.
    private static func hasOuterWhitespace(_ password: String) -> Bool {
        password.first?.isWhitespace == true || password.last?.isWhitespace == true
    }

    static func isValid(_ password: String) -> Bool {
        guard (minimumLength ... maximumLength).contains(password.unicodeScalars.count),
              !hasOuterWhitespace(password) else { return false }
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
    static let maximumLength = 128

    static func isTooLong(_ candidate: String) -> Bool {
        SessionController.normalizedEmail(candidate).unicodeScalars.count > maximumLength
    }

    static func isValid(_ candidate: String) -> Bool {
        let email = SessionController.normalizedEmail(candidate)
        guard email.unicodeScalars.count <= maximumLength, !email.contains(where: \.isWhitespace) else {
            return false
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domainParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return domainParts.count >= 2 && domainParts.allSatisfy { !$0.isEmpty }
    }
}

private struct AuthPageIntro: View {
    let systemImage: String
    let title: String?
    let message: String?

    init(systemImage: String, title: String? = nil, message: String? = nil) {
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
                        .multilineTextAlignment(.center)
                }
                if let message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
