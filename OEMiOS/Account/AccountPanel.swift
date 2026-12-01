import SwiftUI
import UIKit

struct AccountPanel: View {
    @Environment(ProgressSync.self) private var sync
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @State private var nickname = ""
    @State private var avatar: Int?
    @State private var email = ""
    @State private var password = ""
    @State private var repeatPassword = ""
    @State private var otp = ""
    @State private var authMode = "login"
    @State private var sending = false
    @State private var resendAfter = Date.distantPast
    @Environment(\.colorScheme) private var scheme
    @State private var availableWidth: CGFloat = 0
    private enum Field: Hashable { case nickname, email, password, repeatPassword, otp }
    @FocusState private var focused: Field?
    private var busy: Bool { sending || account.busy }
    private var fieldLabelWidth: CGFloat { max(96, min(144, (availableWidth - 32) * 0.32)) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if account.resetToken != nil {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(map.ui("idcard.auth.passwordReset")).font(.title3)
                        if let email = account.resetEmail { Text(email).textSelection(.enabled) }
                        fieldRow("idcard.auth.password", field: .password) {
                            SecureField("", text: $password).textContentType(.newPassword).focused($focused, equals: .password)
                        }
                        fieldRow("idcard.auth.repeatPassword", field: .repeatPassword) {
                            SecureField("", text: $repeatPassword).textContentType(.newPassword).focused($focused, equals: .repeatPassword)
                        }
                        actionButton(map.ui("idcard.profile.save"), disabled: busy || password.range(of: "^(?=.*[A-Z])\\S{8,20}$", options: .regularExpression) == nil || password != repeatPassword) {
                            Task { await account.resetPassword(password, repeated: repeatPassword); if account.resetToken == nil { password = ""; repeatPassword = "" } }
                        }
                        Button(map.ui("language.cancel")) { account.cancelPasswordReset(); password = ""; repeatPassword = "" }
                    }
                } else if let user = account.user {
                    AccountCard().allowsHitTesting(false)
                    fieldRow("idcard.profile.nickName", field: .nickname) {
                        TextField("", text: $nickname).focused($focused, equals: .nickname)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Text(map.ui("idcard.profile.noteNickname"))
                        .font(.custom("HarmonyOSSans-Regular", size: 14.8))
                    DisclosureGroup(map.ui("idcard.profile.avatarHint")) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                            ForEach(1...42, id: \.self) { index in
                                Button { avatar = index } label: {
                                    if let image = OEMResources.image("Source/images/avatar/avt_\(index).webp") {
                                        Image(uiImage: image).resizable().scaledToFill().frame(width: 44, height: 44).clipped()
                                            .overlay(Rectangle().stroke(avatar == index ? OEMPalette.accent : .clear, lineWidth: 3))
                                    }
                                }.buttonStyle(.plain).accessibilityLabel(map.ui("userHub.avatarChoice", ["index": String(index)]))
                                    .accessibilityAddTraits(avatar == index ? .isSelected : [])
                            }
                        }.padding(.vertical, 8)
                    }
                    actionButton(map.ui(account.busy ? "idcard.profile.saving" : "idcard.profile.save"), disabled: account.busy || nickname.trimmingCharacters(in: .whitespacesAndNewlines).range(of: "^[A-Za-z0-9_-]{1,15}$", options: .regularExpression) == nil || (!user.needsProfileSetup && nickname == user.nickname && avatar == user.avatar)) {
                        Task { await account.saveProfile(nickname: nickname, avatar: avatar) }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("UID: " + (user.needsProfileSetup ? map.ui("idcard.unassigned") : user.uid)).font(OEMType.number(14)).textSelection(.enabled)
                        if let email = user.email { Text(email).textSelection(.enabled) }
                    }.font(.custom("HarmonyOSSans-Regular", size: 13.6))
                    Button(map.ui("userHub.tabs.contributions")) { map.panel = .contributions }
                    ProgressSyncControls()
                    actionButton(map.ui("idcard.profile.logout"), disabled: account.busy, destructive: true) { Task { await account.logout() } }
                } else {
                    VStack(spacing: 12) {
                        fieldRow("idcard.auth.email", field: .email) {
                            TextField("", text: $email).focused($focused, equals: .email)
                                .textContentType(.username).keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .submitLabel(.next).onSubmit { focused = authMode == "passwordReset" ? nil : .password }
                        }
                        if authMode != "passwordReset" {
                            fieldRow("idcard.auth.password", field: .password) {
                                SecureField("", text: $password).focused($focused, equals: .password)
                                    .textContentType(authMode == "register" ? .newPassword : .password)
                                    .submitLabel(authMode == "register" ? .next : .go)
                                    .onSubmit { if authMode == "register" { focused = .repeatPassword } else if !busy { submit() } }
                            }
                            if authMode == "register" {
                                fieldRow("idcard.auth.repeatPassword", field: .repeatPassword) {
                                    SecureField("", text: $repeatPassword).focused($focused, equals: .repeatPassword)
                                        .textContentType(.newPassword).submitLabel(.next).onSubmit { focused = .otp }
                                }
                                fieldRow("idcard.auth.verification", field: .otp) {
                                    HStack(spacing: 4) {
                                        TextField("", text: $otp).focused($focused, equals: .otp)
                                            .textContentType(.oneTimeCode).keyboardType(.numberPad)
                                        TimelineView(.periodic(from: .now, by: 1)) { context in
                                            let remaining = max(0, Int(ceil(resendAfter.timeIntervalSince(context.date))))
                                            Button(map.ui(remaining > 0 ? "idcard.auth.resend" : "idcard.auth.send", ["count": String(remaining)])) { Task { await sendCode() } }
                                                .font(.custom("FedraSansPro-Book", size: 13.6).italic())
                                                .fixedSize().disabled(busy || email.isEmpty || remaining > 0)
                                        }
                                    }
                                }
                                Text(map.ui("idcard.auth.pwdRegex"))
                                    .font(.custom("HarmonyOSSans-Regular", size: 12)).multilineTextAlignment(.center)
                            }
                        }
                    }
                    .padding(.top, 24)
                    .disabled(busy)
                    if authMode == "passwordReset" {
                        OEMRichText(html: map.ui("idcard.auth.resetLink"))
                            .font(.custom("HarmonyOSSans-Regular", size: 14.8))
                        actionButton(map.ui("idcard.auth.sendResetLink"), disabled: busy || email.isEmpty) { Task { await requestReset() } }
                    } else {
                        actionButton(map.ui(authMode == "register" ? "idcard.auth.register" : "idcard.auth.signIn"), disabled: busy || email.isEmpty || password.isEmpty) { submit() }
                        if authMode == "login" {
                            Button { authMode = "passwordReset"; focused = .email } label: {
                                Text(map.ui("idcard.auth.forgotPW")).underline()
                            }
                                .font(.custom("HarmonyOSSans-Regular", size: 12).italic())
                                .frame(maxWidth: .infinity, alignment: .trailing).disabled(busy)
                        }
                        divider("OR")
                        VStack(spacing: 12) {
                            ForEach(["Google", "Discord", "GitHub"], id: \.self) { provider in
                                Button { Task { await account.login(provider: provider.lowercased()) } } label: {
                                    HStack(spacing: 8) {
                                        if provider == "Google" {
                                            OEMAssetImage(name: "google").scaledToFit().frame(width: 20, height: 20)
                                        } else {
                                            OEMAssetImage(name: provider == "Discord" ? "discordicon" : "ghicon", template: true)
                                                .scaledToFit().frame(width: 20, height: 20)
                                        }
                                        Text(provider).font(.custom("FedraSansPro-Book", size: 14))
                                    }.frame(maxWidth: .infinity).frame(height: 41.6)
                                        .background(scheme == .dark ? OEMPalette.ink.opacity(0.9) : OEMPalette.paper.opacity(0.75), in: Capsule())
                                        .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
                                }.buttonStyle(.plain).disabled(busy)
                            }

                        }.frame(maxWidth: min(360, max(240, availableWidth * 0.6))).frame(maxWidth: .infinity)
                    }
                    HStack(spacing: 4) {
                        Text(map.ui(authMode == "passwordReset" ? "idcard.auth.backTo" : authMode == "login" ? "idcard.auth.switchToRegisterPrefix" : "idcard.auth.switchToLoginPrefix"))
                        Button {
                            withAnimation(OEMMotion.standard) { authMode = authMode == "login" ? "register" : "login"; account.error = nil; focused = nil }
                        } label: {
                            Text(map.ui(authMode == "passwordReset" ? "idcard.auth.signIn" : authMode == "login" ? "idcard.auth.switchToRegisterAction" : "idcard.auth.switchToLoginAction")).fontWeight(.bold).underline()
                        }.disabled(busy)
                    }.font(.custom("HarmonyOSSans-Regular", size: 14)).frame(maxWidth: .infinity)
                    OEMRichText(html: map.ui("idcard.auth.ack") + map.ui("idcard.auth.ackLink", map.legalLinks))
                        .font(.custom("HarmonyOSSans-Regular", size: 12)).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if let error = account.error {
                    Text(map.message(error)).font(.custom("HarmonyOSSans-Regular", size: 13.6)).foregroundStyle(.red)
                }
            }.padding(16).frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(scheme == .dark ? OEMPalette.ink : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
        .foregroundStyle(OEMPalette.text).tint(OEMPalette.text)
        .background(GeometryReader { geometry in
            Color.clear.onAppear { availableWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in availableWidth = width }
        })
        .navigationTitle(map.ui(account.user != nil ? "idcard.profile.title" : "idcard.auth." + (authMode == "login" ? "signIn" : authMode)))
        .onAppear { nickname = account.user?.nickname ?? ""; avatar = account.user?.avatar }
        .onChange(of: account.user?.nickname) { nickname = account.user?.nickname ?? "" }
        .onChange(of: account.user?.avatar) { avatar = account.user?.avatar }
    }
    private func fieldRow<Content: View>(_ label: String, field: Field, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(map.ui(label)).font(.custom(map.language.hasPrefix("zh") ? "UDShinGoSCGbe-DeB" : "FedraSansPro-Book", size: 16))
                .multilineTextAlignment(.trailing).frame(width: fieldLabelWidth, alignment: .trailing)
            content().font(.custom("FedraSansPro-Book", size: 15.2))
                .padding(.top, 10).frame(height: 39.2)
                .background(focused == field ? OEMPalette.panel : .clear)
                .overlay(alignment: .bottom) { Rectangle().fill(OEMPalette.text).frame(height: 3) }
                .accessibilityLabel(map.ui(label))
            OEMAssetImage(name: "prev", template: true).scaledToFit().frame(width: 10, height: 16)
                .opacity(focused == field ? 1 : 0).frame(width: 18)
                .accessibilityHidden(true)
        }
    }
    private func divider(_ title: String) -> some View {
        ZStack {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: OEMPalette.text, location: 0.15), .init(color: OEMPalette.text, location: 0.65), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing).frame(height: 1.5)
            Text(title).font(.custom("FedraSansPro-Book", size: 13).weight(.bold)).padding(.horizontal, 8)
                .background(scheme == .dark ? OEMPalette.ink : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }
    private func actionButton(_ title: String, disabled: Bool, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.custom("HarmonyOSSans-Regular", size: 15).weight(.semibold))
                Spacer(minLength: 8)
                OEMAssetImage(name: destructive ? "close" : "submit", template: true).scaledToFit().frame(width: 20, height: 20)
            }.padding(.horizontal, 14).frame(minHeight: 44)
                .foregroundStyle(destructive ? .white : OEMPalette.charcoal)
                .background(destructive ? Color(red: 189 / 255, green: 29 / 255, blue: 32 / 255) : OEMPalette.accent, in: RoundedRectangle(cornerRadius: 3))
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.5 : 1)
    }
    private func submit() {
        guard !busy, !email.isEmpty, !password.isEmpty else { return }
        focused = nil
        Task {
            if authMode == "register" { await register() }
            else { await account.login(email: email, password: password, locale: map.language) }
            if account.user != nil { password = ""; repeatPassword = ""; otp = "" }
        }
    }
    private func sendCode() async {
        sending = true
        account.error = nil
        defer { sending = false }
        do {
            let _: OEMAPI.Empty = try await OEMAPI.request("auth/v1/email-otp/send-verification-otp", method: "POST", body: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "type": "sign-in", "locale": map.language])
            resendAfter = Date().addingTimeInterval(100)
        } catch {}
    }
    private func register() async {
        guard password.range(of: "^(?=.*[A-Z])\\S{8,20}$", options: .regularExpression) != nil else { account.error = map.ui("idcard.auth.hints.112"); return }
        guard password == repeatPassword else { account.error = map.ui("idcard.auth.hints.113"); return }
        guard !otp.isEmpty else { account.error = map.ui("idcard.auth.hints.121"); return }
        sending = true
        account.error = nil
        defer { sending = false }
            let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let local = String(normalizedEmail.split(separator: "@").first ?? "").replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "", options: .regularExpression)
            let name = local.count >= 2 ? String(local.prefix(26)) : "Traveler"
            await account.register(email: normalizedEmail, password: password, otp: otp, name: name, locale: map.language)
    }
    private func requestReset() async {
        sending = true
        account.error = nil
        defer { sending = false }
        do {
            let _: OEMAPI.Empty = try await OEMAPI.request("auth/v1/native/forget-password", method: "POST", body: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "locale": map.language])
        } catch {}
    }

}
