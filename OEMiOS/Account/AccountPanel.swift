import SwiftUI

struct AccountPanel: View {
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @State private var nickname = ""
    @State private var avatar: Int?
    @FocusState private var editingNickname: Bool

    var body: some View {
        if let user = account.user {
            #if DEBUG
            if let fixture = LaunchOptions.progressFixture {
                ScrollViewReader { proxy in
                    profileForm(user)
                        .task {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            proxy.scrollTo(fixture == .conflict ? "progress-conflict" : "progress-sync", anchor: .top)
                        }
                }
            } else {
                profileForm(user)
            }
            #else
            profileForm(user)
            #endif
        }
    }

    private func profileForm(_ user: OEMAPI.User) -> some View {
        Form {
            Section {
                AccountCard().allowsHitTesting(false).accessibilityHidden(true)
            }
            Section {
                TextField(map.ui("idcard.profile.nickName"), text: $nickname)
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editingNickname)
                    .submitLabel(.done)
                    .onSubmit { save(user: user) }
                DisclosureGroup(map.ui("idcard.profile.avatarHint")) {
                    avatarPicker
                }
                Button(map.ui(account.busy ? "idcard.profile.saving" : "idcard.profile.save")) {
                    save(user: user)
                }
                .disabled(!canSave(user: user))
            } footer: {
                Text(map.ui("app.profile.nicknameRule"))
            }
            .disabled(account.busy)

            if let error = auth.feedback {
                Section { AuthFeedback(error: error, notice: nil) }
            }
            Section {
                LabeledContent("UID", value: user.needsProfileSetup ? map.ui("idcard.unassigned") : user.uid)
                    .textSelection(.enabled)
                if let email = user.email {
                    AuthIdentifier(value: email).textSelection(.enabled)
                }
                NavigationLink(map.ui("userHub.tabs.contributions")) { UserCenterPanel() }
            }
            ProgressSyncControls()
            Section {
                Button(map.ui("idcard.profile.logout"), role: .destructive, action: auth.logout)
                    .disabled(account.busy)
            }
        }
        .formStyle(.grouped)
        .font(.body)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(map.ui("idcard.profile.title"))
        .onChange(of: user.nickname, initial: true) { _, value in nickname = value }
        .onChange(of: user.avatar, initial: true) { _, value in avatar = value }
    }

    private var avatarPicker: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
            ForEach(1...42, id: \.self) { index in
                Button { avatar = index } label: {
                    if let image = OEMResources.image("Source/images/avatar/avt_\(index).webp") {
                        Image(uiImage: image).resizable().scaledToFill().frame(width: 44, height: 44)
                            .clipShape(Circle())
                            .overlay { Circle().strokeBorder(avatar == index ? Color.accentColor : .clear, lineWidth: 3) }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(map.ui("userHub.avatarChoice", ["index": String(index)]))
                .accessibilityAddTraits(avatar == index ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
    }

    private var normalizedNickname: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func canSave(user: OEMAPI.User) -> Bool {
        !account.busy && AuthInput.validNickname(normalizedNickname)
            && (user.needsProfileSetup || normalizedNickname != user.nickname || avatar != user.avatar)
    }

    private func save(user: OEMAPI.User) {
        guard canSave(user: user) else { return }
        editingNickname = false
        auth.saveProfile(nickname: normalizedNickname, avatar: avatar)
    }
}
