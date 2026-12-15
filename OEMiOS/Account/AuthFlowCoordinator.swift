import Network
import Observation
import UIKit

enum AuthIntent: Equatable { case account, locator }

enum AuthStep: Equatable {
    case entry
    case password(email: String)
    case register(email: String)
    case forgotPassword(email: String)
    case resetPreview(token: String)
    case resetPassword(token: String, email: String)

    var email: String? {
        switch self {
        case let .password(email), let .register(email), let .forgotPassword(email),
             let .resetPassword(_, email): email
        case .entry, .resetPreview: nil
        }
    }
}

enum AuthPresentation: Identifiable, Equatable {
    case returningWelcome
    case authSheet(step: AuthStep)
    case profile

    enum ID { case returningWelcome, authSheet, profile }
    var id: ID {
        switch self {
        case .returningWelcome: .returningWelcome
        case .authSheet: .authSheet
        case .profile: .profile
        }
    }
}

struct RootModal: Identifiable, Equatable {
    enum Kind { case sheet, returningCover }

    enum Request: Equatable {
        case authSheet(UUID), returningCover(UUID), panel

        var kind: Kind { if case .returningCover = self { .returningCover } else { .sheet } }
    }

    let request: Request
    let id = UUID()
}

struct RootModalState {
    private(set) var active: RootModal?
    private(set) var dismissing: RootModal?

    func hosted(_ kind: RootModal.Kind) -> RootModal? {
        if active?.request.kind == kind { return active }
        if dismissing?.request.kind == kind { return dismissing }
        return nil
    }

    // UIKit finishes dismissing the current host before it presents another.
    mutating func synchronize(with request: RootModal.Request?) {
        guard dismissing == nil, active?.request != request else { return }
        if let active { _ = beginDismissal(active) }
        else { active = request.map { RootModal(request: $0) } }
    }

    mutating func beginDismissal(_ modal: RootModal) -> Bool {
        guard active == modal else { return false }
        dismissing = modal
        active = nil
        return true
    }

    mutating func finishDismissal(_ modal: RootModal) -> Bool {
        guard dismissing == modal else { return false }
        dismissing = nil
        return true
    }
}

enum AuthInput {
    static func normalizedEmail(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func validEmail(_ value: String) -> Bool {
        value.utf8.count <= 254 &&
            matches(#"[a-z0-9_+'-]+(?:\.[a-z0-9_+'-]+)*@(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}"#, value)
    }

    static func validPassword(_ value: String) -> Bool {
        matches(#"(?=.*[A-Z])\S{8,20}"#, value)
    }

    static func validNickname(_ value: String) -> Bool {
        matches(#"[A-Za-z0-9_-]{2,26}"#, value)
    }

    static func verificationDigits(_ value: String) -> String {
        String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
    }

    private static func matches(_ pattern: String, _ value: String) -> Bool {
        value.range(of: "^(?:\(pattern))$", options: .regularExpression) == value.startIndex..<value.endIndex
    }
}

@MainActor @Observable final class AuthFlowCoordinator {
    let account: AccountState
    private(set) var activePresentation: AuthPresentation? {
        didSet {
            if oldValue?.id != activePresentation?.id { presentationToken = UUID() }
        }
    }
    private(set) var presentedChildSheet: AuthStep?
    private(set) var presentationToken = UUID()
    private(set) var flowID = UUID()
    private(set) var pendingIntent: AuthIntent?
    private(set) var resendDeadlines: [String: Date] = [:]
    private(set) var locatorRequest: UUID?
    private(set) var restoring = true
    private(set) var notice: String?
    private var validationError: String?
    private var operationError: String?
    private var deferredReset: String?
    @ObservationIgnored private var action: Task<Void, Never>?

    init(account: AccountState = .shared) { self.account = account }

    var feedback: String? { validationError ?? operationError }

    var canSubmitAuthentication: Bool {
        #if DEBUG
        return LaunchOptions.pointDetailFixture == nil
        #else
        return true
        #endif
    }

    var offersProviderSignIn: Bool {
        #if DEBUG
        return canSubmitAuthentication && Self.supportsProviderSignIn(at: OEMAPI.base)
        #else
        return true
        #endif
    }

    #if DEBUG
    private static func supportsProviderSignIn(at endpoint: URL) -> Bool {
        guard endpoint.scheme?.lowercased() == "http" else { return true }
        guard let host = endpoint.host(percentEncoded: false)?.lowercased() else { return false }
        // Bayes rejects the provider flow for LAN HTTP development endpoints.
        return host == "localhost" || host == "localhost." || IPv4Address(host)?.rawValue.first == 127
            || IPv6Address(host) == .loopback
    }
    #endif

    var rememberedMethod: LastAuthMethod? {
        guard let method = account.lastMethod, method.method == .email || offersProviderSignIn else { return nil }
        return method
    }

    func completeRestore() {
        restoring = false
        if case let .authSheet(.resetPreview(token)) = activePresentation {
            previewReset(token: token)
        } else if let pendingIntent {
            open(pendingIntent)
        } else if account.user?.needsProfileSetup == true {
            activePresentation = .profile
        }
    }

    func openAccount() { open(.account) }
    func openForLocator() { open(.locator) }

    private func open(_ intent: AuthIntent) {
        if case .authSheet(.resetPreview) = activePresentation { return }
        if case .authSheet(.resetPassword) = activePresentation { return }
        pendingIntent = intent
        guard !restoring else { return }
        if let user = account.user {
            if intent == .locator, !user.needsProfileSetup {
                continueToLocator()
            } else {
                if activePresentation != .profile { startFlow() }
                activePresentation = .profile
            }
        } else if activePresentation == nil {
            startFlow()
            activePresentation = rememberedMethod == nil ? .authSheet(step: .entry) : .returningWelcome
        }
    }

    func dismiss() {
        startFlow()
        pendingIntent = nil
        activePresentation = nil
    }

    func dismissChild() {
        guard presentedChildSheet != nil else { return }
        startFlow()
        reconcileRememberedMethod()
    }

    func openChild(at step: AuthStep = .entry) {
        guard activePresentation == .returningWelcome, presentedChildSheet == nil else { return }
        startFlow()
        presentedChildSheet = step
    }

    func go(to step: AuthStep) {
        guard action == nil else { return }
        operationError = nil
        setStep(step)
    }

    func fieldEdited() {
        validationError = nil
    }

    func continueWithEmail(_ input: String) {
        guard action == nil, let email = validatedEmail(input) else { return }
        go(to: .password(email: email))
    }

    func signIn(email: String, password: String, locale: String) {
        guard !password.isEmpty else { validationError = "idcard.auth.hints.111"; return }
        run { flow in
            if await self.account.login(email: email, password: password, locale: locale), self.isCurrent(flow) {
                self.didSignIn()
            }
        }
    }

    func register(email: String, password: String, repeated: String, otp: String, locale: String) {
        guard validatePassword(password, repeated: repeated) else { return }
        guard !otp.isEmpty else { validationError = "idcard.auth.hints.121"; return }
        guard otp.count == 6 else { validationError = "idcard.auth.hints.122"; return }
        run { flow in
            if await self.account.register(email: email, password: password, otp: otp, locale: locale), self.isCurrent(flow) {
                self.didSignIn()
            }
        }
    }

    func signIn(provider: AuthMethod) {
        guard offersProviderSignIn else { return }
        run { flow in
            if await self.account.login(provider: provider), self.isCurrent(flow) { self.didSignIn() }
        }
    }

    func signInWithApple(in window: UIWindow) {
        guard offersProviderSignIn else { return }
        run { flow in
            if await self.account.loginWithApple(in: window), self.isCurrent(flow) { self.didSignIn() }
        }
    }

    func sendVerification(email: String, locale: String) {
        let email = AuthInput.normalizedEmail(email)
        guard resendDeadlines[email, default: .distantPast] <= .now else { return }
        run { flow in
            if let deadline = await self.account.sendVerificationOTP(email: email, locale: locale), self.isCurrent(flow) {
                self.resendDeadlines = self.resendDeadlines.filter { $0.value > .now }
                self.resendDeadlines[email] = deadline
            }
        }
    }

    func requestReset(email input: String, locale: String) {
        guard action == nil, let email = validatedEmail(input) else { return }
        run { flow in
            if await self.account.requestPasswordReset(email: email, locale: locale), self.isCurrent(flow) {
                self.notice = "app.auth.resetRequested"
            }
        }
    }

    func openReset(token: String) {
        if activePresentation == .authSheet(step: .resetPreview(token: token)) { return }
        if case .authSheet(.resetPassword(let current, _)) = activePresentation, current == token { return }
        startFlow()
        if activePresentation?.id == .authSheet { presentationToken = UUID() }
        activePresentation = .authSheet(step: .resetPreview(token: token))
        previewReset(token: token)
    }

    func previewReset(token: String) {
        guard !restoring, activePresentation == .authSheet(step: .resetPreview(token: token)) else { return }
        if account.busy { deferredReset = token; return }
        deferredReset = nil
        run { flow in
            if let email = await self.account.preparePasswordReset(token: token), self.isCurrent(flow) {
                self.setStep(.resetPassword(token: token, email: email))
            }
        }
    }

    func resetPassword(token: String, email: String, password: String, repeated: String) {
        guard validatePassword(password, repeated: repeated) else { return }
        run { flow in
            if await self.account.resetPassword(token: token, password: password, repeated: repeated), self.isCurrent(flow) {
                self.setStep(.password(email: email), notice: "idcard.auth.hints.202")
            }
        }
    }

    func saveProfile(nickname: String, avatar: Int?) {
        run { flow in
            guard await self.account.saveProfile(nickname: nickname, avatar: avatar), self.isCurrent(flow) else { return }
            if self.pendingIntent == .locator, self.account.user?.needsProfileSetup == false { self.continueToLocator() }
        }
    }

    func logout() {
        run { flow in
            await self.account.logout()
            if self.isCurrent(flow), self.account.user == nil { self.dismiss() }
        }
    }

    func handleAppleCredentialRevocation() async {
        await account.checkAppleCredentialRevocation()
        reconcileRememberedMethod()
    }

    func reconcileRememberedMethod() {
        if rememberedMethod == nil, activePresentation == .returningWelcome, presentedChildSheet == nil, action == nil {
            activePresentation = .authSheet(step: .entry)
        }
    }

    func accountDidBecomeIdle() {
        if let deferredReset { previewReset(token: deferredReset) }
    }

    func accountSessionDidChange() {
        guard !restoring, action == nil else { return }
        if let user = account.user {
            switch activePresentation {
            case .returningWelcome, .authSheet(.entry), .authSheet(.password), .authSheet(.register), .authSheet(.forgotPassword):
                didSignIn()
            case .profile where pendingIntent == .locator && !user.needsProfileSetup:
                continueToLocator()
            default:
                break
            }
        } else if activePresentation == .profile {
            dismiss()
        }
    }

    private func didSignIn() {
        guard let user = account.user else { return }
        if user.needsProfileSetup {
            startFlow()
            activePresentation = .profile
        } else if pendingIntent == .locator {
            continueToLocator()
        } else {
            dismiss()
        }
    }

    private func continueToLocator() {
        dismiss()
        locatorRequest = UUID()
    }

    private func startFlow() {
        flowID = UUID()
        action?.cancel()
        action = nil
        validationError = nil
        operationError = nil
        deferredReset = nil
        notice = nil
        presentedChildSheet = nil
    }

    private func setStep(_ step: AuthStep, notice: String? = nil) {
        self.notice = notice
        validationError = nil
        if activePresentation == .returningWelcome { presentedChildSheet = step }
        else { activePresentation = .authSheet(step: step) }
    }

    private func run(_ work: @escaping @MainActor (UUID) async -> Void) {
        guard canSubmitAuthentication, action == nil, !account.busy else { return }
        if activePresentation == .profile { operationError = nil }
        let flow = flowID
        action = Task {
            guard isCurrent(flow) else { return }
            if account.busy {
                action = nil
                if case let .authSheet(.resetPreview(token)) = activePresentation { deferredReset = token }
                return
            }
            await work(flow)
            guard isCurrent(flow) else { return }
            // Replace the displayed feedback only when the new request finishes.
            validationError = nil
            operationError = account.error
            if operationError != nil { notice = nil }
            action = nil
            reconcileRememberedMethod()
            accountSessionDidChange()
        }
    }

    private func isCurrent(_ flow: UUID) -> Bool { flowID == flow && !Task.isCancelled }

    private func validatedEmail(_ input: String) -> String? {
        let email = AuthInput.normalizedEmail(input)
        guard !email.isEmpty else { validationError = "idcard.auth.hints.101"; return nil }
        guard AuthInput.validEmail(email) else { validationError = "idcard.auth.hints.102"; return nil }
        return email
    }

    private func validatePassword(_ password: String, repeated: String) -> Bool {
        guard !password.isEmpty else { validationError = "idcard.auth.hints.111"; return false }
        guard AuthInput.validPassword(password) else { validationError = "idcard.auth.hints.112"; return false }
        guard password == repeated else { validationError = "idcard.auth.hints.113"; return false }
        return true
    }

    #if DEBUG
    func showFixture(_ preview: LaunchOptions.AuthPreview) {
        startFlow()
        restoring = false
        pendingIntent = nil
        let email = LaunchOptions.authEmail
        switch preview {
        case .welcome:
            activePresentation = offersProviderSignIn || rememberedMethod != nil ? .returningWelcome : .authSheet(step: .entry)
        case .sheet: activePresentation = .authSheet(step: .entry)
        case .password: activePresentation = .authSheet(step: .password(email: email))
        case .register: activePresentation = .authSheet(step: .register(email: email))
        case .forgot: activePresentation = .authSheet(step: .forgotPassword(email: email))
        case .reset: activePresentation = .authSheet(step: .resetPassword(token: "fixture", email: email))
        case .profile:
            account.installProfileFixture()
            activePresentation = .profile
        }
    }
    #endif
}
