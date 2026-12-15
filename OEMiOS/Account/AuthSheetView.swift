import SwiftUI

struct AuthSheetView: View {
    let step: AuthStep
    let regularWidth: Bool
    let availableHeight: CGFloat
    let close: () -> Void
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var contentHeight: CGFloat?
    @State private var entryHeight = minimumEntryHeight
    @State private var userExpanded = false
    @State private var email = ""
    @State private var password = ""
    @State private var repeated = ""
    @State private var otp = ""
    private enum Field: Hashable { case email, password, repeated, otp }
    @FocusState private var focused: Field?

    private var busy: Bool { auth.account.busy }
    private static let minimumEntryHeight: CGFloat = 596
    private let toolbarHeight: CGFloat = 60
    private let scrollEdgeExtension: CGFloat = 112
    private var maximumHeight: CGFloat { availableHeight > 0 ? max(1, availableHeight - 36) : .infinity }
    private var footerPadding: CGFloat {
        // The floating form adds its own inset below the scroll viewport.
        if #available(iOS 26.0, *), regularWidth { return 16 }
        return 22
    }
    private var requiresLarge: Bool {
        step != .entry || focused != nil || typeSize.isAccessibilitySize || verticalSizeClass == .compact
            || entryHeight > maximumHeight
    }

    private var detentSelection: Binding<PresentationDetent> {
        Binding(get: { requiresLarge || userExpanded ? .large : .height(entryHeight) },
                set: { if !requiresLarge { userExpanded = $0 == .large } })
    }

    var body: some View {
        sizedSheet
            .foregroundStyle(AuthPalette.ink(scheme))
            .tint(AuthPalette.ink(scheme))
            .presentationDragIndicator(.hidden)
            .presentationCornerRadius(34)
            .presentationBackground(AuthPalette.sheet(scheme))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: step)
            .onChange(of: requiresLarge) { userExpanded = false }
            .onChange(of: step, initial: true) { _, current in
                if let address = current.email { email = address }
                password = ""
                repeated = ""
                otp = ""
            }
    }

    @ViewBuilder private var sizedSheet: some View {
        if regularWidth, #available(iOS 18.0, *) {
            sheet.presentationSizing(.form.fitted(horizontal: false, vertical: true))
        } else {
            sheet.presentationDetents(requiresLarge ? [.large] : [.height(entryHeight), .large], selection: detentSelection)
                .presentationContentInteraction(.scrolls)
        }
    }

    private var sheet: some View {
        let fittedHeight = min((contentHeight ?? 560) + toolbarHeight, maximumHeight)
        let measuresEntry = step == .entry && !busy && auth.feedback == nil && auth.notice == nil
        let scrollView = ScrollView {
            VStack(spacing: step == .entry ? 12 : 20) {
                formContent
                    .transition(.opacity)
            }
            .padding(.horizontal, 24)
            .padding(.top, step == .entry ? 2 : 12)
            .padding(.bottom, footerPadding)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if regularWidth { contentHeight = height }
            }
            .onGeometryChange(for: CGFloat?.self, of: { measuresEntry ? $0.size.height : nil }) { height in
                if let height { entryHeight = max(Self.minimumEntryHeight, ceil(toolbarHeight + height)) }
            }
        }
        .accessibilityIdentifier("auth.sheet")
        .scrollDismissesKeyboard(.interactively)
        return Group {
            if #available(iOS 26.0, *) {
                scrollView
                    .softScrollEdges(edges: .top)
                    // Extend the native blur below the brand while keeping the form's resting inset.
                    .contentMargins(.top, -scrollEdgeExtension, for: .scrollContent)
                    .safeAreaBar(edge: .top, spacing: 0) {
                        toolbar.padding(.bottom, scrollEdgeExtension)
                    }
            } else {
                scrollView.scrollBar(edge: .top) { toolbar }
            }
        }
        .frame(idealHeight: regularWidth ? fittedHeight : nil, maxHeight: regularWidth ? fittedHeight : nil)
    }

    private var toolbar: some View {
        HStack {
            if let backStep {
                AuthToolbarButton(icon: "chevron.backward", title: map.ui("app.auth.back")) {
                    focused = nil
                    auth.go(to: backStep)
                }
                .disabled(busy)
                .accessibilityIdentifier("auth.back")
            }
            Spacer(minLength: 12)
            AuthToolbarButton(icon: "xmark", title: map.ui("common.close")) {
                focused = nil
                close()
            }
            .accessibilityIdentifier("auth.close")
        }
        .overlay(alignment: .trailing) {
            if busy || (auth.restoring && isResetPreview) {
                AuthRequestProgress().padding(.trailing, 56)
            }
        }
        .overlay {
            AuthBrandMark()
                .frame(width: 40, height: 40)
                #if DEBUG
                .accessibilityIdentifier("auth.brand")
                .accessibilityHidden(LaunchOptions.authPreview == nil)
                #else
                .accessibilityHidden(true)
                #endif
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var isResetPreview: Bool { if case .resetPreview = step { true } else { false } }

    private var backStep: AuthStep? {
        switch step {
        case .password: .entry
        case let .register(email), let .forgotPassword(email): .password(email: email)
        case .entry, .resetPreview, .resetPassword: nil
        }
    }

    @ViewBuilder private var formContent: some View {
        switch step {
        case .entry: entry
        case let .password(email): signIn(email: email)
        case let .register(email): register(email: email)
        case .forgotPassword: forgotPassword
        case let .resetPreview(token): resetPreview(token: token)
        case let .resetPassword(token, email): resetPassword(token: token, email: email)
        }
    }

    private var entry: some View {
        Group {
            heading(map.ui("app.auth.entryTitle"))
            VStack(spacing: 12) {
                emailField
                AuthActionButton(title: map.ui("app.auth.continue"), primary: true, action: advanceFromEmail)
                    .accessibilityIdentifier("auth.continue")
            }
            .disabled(busy)
            feedback
            if auth.offersProviderSignIn {
                AuthDivider()
                VStack(spacing: 10) {
                    AppleContinueButton(action: auth.signInWithApple)
                    ForEach([AuthMethod.google, .discord, .github], id: \.self) { method in
                        AuthProviderButton(method: method) { auth.signIn(provider: method) }
                    }
                }
                .disabled(busy)
            }
            AuthLegalText()
        }
    }

    private func signIn(email: String) -> some View {
        let submit = {
            focused = nil
            auth.signIn(email: email, password: password, locale: map.language)
        }
        return Group {
            heading(signInTitle, email: email)
            VStack(spacing: 12) {
                if auth.notice != nil { feedback }
                passwordField("idcard.auth.password", text: $password, field: .password, new: false, submit: submit)
                textLink(map.ui("idcard.auth.forgotPW")) {
                    focused = nil
                    auth.go(to: .forgotPassword(email: email))
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                AuthActionButton(title: signInTitle, primary: true, action: submit)
                    .disabled(!auth.canSubmitAuthentication)
            }
            .disabled(busy)
            if auth.notice == nil { feedback }
            switchLink(prefix: "idcard.auth.switchToRegisterPrefix", action: "idcard.auth.switchToRegisterAction") {
                auth.go(to: .register(email: email))
            }
        }
    }

    private func register(email: String) -> some View {
        Group {
            heading(map.ui("idcard.auth.register"), email: email)
            VStack(spacing: 12) {
                passwordField("idcard.auth.password", text: $password, field: .password, new: true, label: .next) {
                    focused = .repeated
                }
                passwordField("idcard.auth.repeatPassword", text: $repeated, field: .repeated, new: true, label: .next) {
                    focused = .otp
                }
                verificationField(email: email)
                passwordRule
                AuthActionButton(title: map.ui("idcard.auth.register"), primary: true) {
                    focused = nil
                    auth.register(email: email, password: password, repeated: repeated, otp: otp, locale: map.language)
                }
                .disabled(!auth.canSubmitAuthentication)
            }
            .disabled(busy)
            feedback
            switchLink(prefix: "idcard.auth.switchToLoginPrefix", action: "idcard.auth.switchToLoginAction") {
                auth.go(to: .password(email: email))
            }
        }
    }

    private var forgotPassword: some View {
        Group {
            heading(map.ui("idcard.auth.passwordReset"))
            VStack(alignment: .leading, spacing: 16) {
                emailField
                OEMRichText(html: map.ui("idcard.auth.resetLink"))
                    .font(.subheadline)
                    .foregroundStyle(AuthPalette.muted(scheme))
                AuthActionButton(title: map.ui("idcard.auth.sendResetLink"), primary: true, action: requestReset)
                    .disabled(!auth.canSubmitAuthentication)
            }
            .disabled(busy)
            feedback
        }
    }

    private func resetPreview(token: String) -> some View {
        Group {
            heading(map.ui("idcard.auth.passwordReset"))
            feedback
            if let error = auth.feedback, error != "idcard.auth.hints.601" {
                AuthActionButton(title: map.ui("userHub.retry")) { auth.previewReset(token: token) }
                    .disabled(busy)
            }
        }
    }

    private func resetPassword(token: String, email: String) -> some View {
        let submit = {
            focused = nil
            auth.resetPassword(token: token, email: email, password: password, repeated: repeated)
        }
        return Group {
            heading(map.ui("idcard.auth.passwordReset"), email: email)
            VStack(spacing: 12) {
                passwordField("idcard.auth.newPassword", text: $password, field: .password, new: true, label: .next) {
                    focused = .repeated
                }
                passwordField("idcard.auth.repeatPassword", text: $repeated, field: .repeated, new: true, submit: submit)
                passwordRule
                AuthActionButton(title: map.ui("idcard.auth.sendResetLink"), primary: true, action: submit)
            }
            .disabled(busy)
            feedback
        }
    }

    private func heading(_ title: String, email: String? = nil) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let email {
                AuthIdentifier(value: email)
                    .font(.subheadline)
                    .foregroundStyle(AuthPalette.muted(scheme))
            }
        }
        .multilineTextAlignment(.center)
    }

    private var emailField: some View {
        let title = fieldTitle("idcard.auth.email")
        return TextField(title, text: $email, prompt: Text(title).foregroundStyle(AuthPalette.muted(scheme)))
            .font(.body)
            .textContentType(.username)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .environment(\.layoutDirection, .leftToRight)
            .submitLabel(step == .entry ? .next : .go)
            .focused($focused, equals: .email)
            .onSubmit { if step == .entry { advanceFromEmail() } else { requestReset() } }
            .onChange(of: email) { auth.fieldEdited() }
            .authCapsule()
            .accessibilityIdentifier("auth.email")
    }

    private func passwordField(_ key: String, text: Binding<String>, field: Field, new: Bool,
                               label: SubmitLabel = .go, submit: @escaping () -> Void) -> some View {
        let title = fieldTitle(key)
        return SecureField(title, text: text, prompt: Text(title).foregroundStyle(AuthPalette.muted(scheme)))
            .font(.body)
            .textContentType(new ? .newPassword : .password)
            .focused($focused, equals: field)
            .submitLabel(label)
            .onSubmit(submit)
            .onChange(of: text.wrappedValue) { auth.fieldEdited() }
            .authCapsule()
            .accessibilityIdentifier(field == .password ? "auth.password" : "auth.repeatedPassword")
    }

    private func verificationField(email: String) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 8))
        let title = fieldTitle("idcard.auth.verification")
        return layout {
            TextField(title, text: $otp, prompt: Text(title).foregroundStyle(AuthPalette.muted(scheme)))
                .font(.body)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .focused($focused, equals: .otp)
                .onChange(of: otp) { _, value in
                    let digits = AuthInput.verificationDigits(value)
                    if digits != value { otp = digits }
                    auth.fieldEdited()
                }
                .accessibilityIdentifier("auth.otp")
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let deadline = auth.resendDeadlines[email] ?? .distantPast
                let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
                Button {
                    auth.sendVerification(email: email, locale: map.language)
                } label: {
                    Text(map.ui(remaining == 0 ? "idcard.auth.send" : "idcard.auth.resend", ["count": String(remaining)]))
                        .font(.caption.weight(.semibold))
                        .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
                        .authCapsule(minHeight: 44, verticalPadding: 6, expands: false)
                }
                .buttonStyle(AuthButtonStyle())
                .disabled(remaining > 0 || !auth.canSubmitAuthentication)
                .accessibilityIdentifier("auth.otp.send")
            }
        }
        .authCapsule(verticalPadding: typeSize.isAccessibilitySize ? 12 : 4)
    }

    private var passwordRule: some View {
        Text(map.ui("idcard.auth.pwdRegex"))
            .font(.caption)
            .foregroundStyle(AuthPalette.muted(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var feedback: some View { AuthFeedback(error: auth.feedback, notice: auth.notice) }

    private func switchLink(prefix: String, action: String, perform: @escaping () -> Void) -> some View {
        textLink(map.ui(prefix) + " " + map.ui(action)) {
            focused = nil
            perform()
        }
        .disabled(busy)
    }

    private func textLink(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(minHeight: 44)
        }
        .buttonStyle(AuthButtonStyle())
    }

    private var signInTitle: String {
        map.ui("idcard.auth.signIn").trimmingCharacters(in: CharacterSet(charactersIn: ".。"))
    }

    private func fieldTitle(_ key: String) -> String {
        map.ui(key).trimmingCharacters(in: CharacterSet(charactersIn: " :："))
    }

    private func advanceFromEmail() {
        focused = nil
        auth.continueWithEmail(email)
    }

    private func requestReset() {
        focused = nil
        auth.requestReset(email: email, locale: map.language)
    }
}
