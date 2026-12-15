import SwiftUI

struct ReturningAuthView: View {
    let regularWidth: Bool
    let availableHeight: CGFloat
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 28)
                    brand
                    Spacer(minLength: 36)
                    controls
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: 520)
                .frame(minHeight: geometry.size.height)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .topTrailing) {
                if auth.account.busy { AuthRequestProgress().padding(16) }
            }
            .accessibilityHidden(auth.presentedChildSheet != nil)
        }
        .background(AuthPalette.page(scheme).ignoresSafeArea())
        .foregroundStyle(AuthPalette.ink(scheme))
        .tint(AuthPalette.ink(scheme))
        .sheet(isPresented: Binding(
            get: { auth.presentedChildSheet != nil },
            set: { if !$0 { auth.dismissChild() } }
        )) {
            AuthSheetView(step: auth.presentedChildSheet ?? .entry, regularWidth: regularWidth,
                          availableHeight: availableHeight, close: auth.dismissChild)
                .id(auth.flowID)
                .environment(auth)
                .environment(map)
                .environment(\.locale, Locale(identifier: map.language))
                .environment(\.layoutDirection, map.layoutDirection)
                .preferredColorScheme(map.colorScheme)
        }
    }

    private var brand: some View {
        VStack(spacing: 16) {
            AuthBrandMark()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            Text(map.ui("meta.title"))
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            VStack(spacing: 14) {
                if let remembered = auth.rememberedMethod {
                    rememberedRow(remembered)
                    if auth.offersProviderSignIn {
                        AuthDivider()
                        if remembered.method == .apple {
                            AuthProviderButton(method: .google) { auth.signIn(provider: .google) }
                        } else {
                            AppleContinueButton(action: auth.signInWithApple)
                        }
                    }
                }
                AuthActionButton(title: map.ui("app.auth.entryTitle")) { auth.openChild() }
            }
            .disabled(auth.account.busy)
            AuthFeedback(error: auth.feedback, notice: nil)
            Button(map.ui("common.skip"), action: auth.dismiss)
                .font(.headline)
                .frame(minHeight: 44)
                .buttonStyle(AuthButtonStyle())
            AuthLegalText().padding(.top, 8)
        }
    }

    @ViewBuilder private func rememberedRow(_ remembered: LastAuthMethod) -> some View {
        if remembered.method == .apple {
            VStack(spacing: 8) {
                if let subtitle = remembered.displaySubtitle {
                    AuthIdentifier(value: subtitle, isEmail: remembered.normalizedEmail != nil)
                        .font(.subheadline)
                        .foregroundStyle(AuthPalette.muted(scheme))
                        .multilineTextAlignment(.center)
                }
                AppleContinueButton(remembered: true, action: auth.signInWithApple)
            }
        } else {
            AuthProviderButton(method: remembered.method, remembered: remembered) {
                if remembered.method == .email {
                    auth.openChild(at: remembered.normalizedEmail.map { .password(email: $0) } ?? .entry)
                } else {
                    auth.signIn(provider: remembered.method)
                }
            }
        }
    }
}
