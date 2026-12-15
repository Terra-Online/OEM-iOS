import SwiftUI

struct LocatorPanel: View {
    @Environment(LocatorState.self) private var locator
    @Environment(LayerPreviewState.self) private var preview
    @Environment(AccountState.self) private var account
    @Environment(MapState.self) private var map
    @State private var binding: OEMAPI.BindingSummary?
    @State private var error: String?
    @State private var provider = "skland"
    @State private var tokenInput = ""
    @State private var roles: [OEMAPI.Role] = []
    @State private var selectedRole = ""
    @State private var flowID = ""
    @State private var busy = false
    @State private var loadedSession: UUID?
    @State private var changingBinding = false
    @State private var readyAfter: Date?
    @State private var action: Task<Void, Never>?

    private var links: (home: String, official: String, api: String) {
        provider == "skland"
            ? ("https://www.skland.com", "https://endfield.hypergryph.com", "https://web-api.hypergryph.com/account/info/hg")
            : ("https://www.skport.com", "https://endfield.gryphline.com", "https://web-api.gryphline.com/cookie_store/account_token")
    }

    var body: some View {
        let expected = account.sessionID
        Form {
            if loadedSession == expected, account.user != nil, let binding {
                let current = locator.bindingSummary ?? binding
                if current.bound && !changingBinding {
                    boundSections(current, expected: expected)
                } else {
                    bindingSections(expected: expected)
                }
                if let error = error ?? locator.error {
                    Section { Text(map.ui(error)).foregroundStyle(.red) }
                }
                if busy {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if account.user == nil {
                ContentUnavailableView(map.ui("app.account.login"), systemImage: "location.slash")
            } else if loadedSession != expected || (binding == nil && busy) {
                ProgressView()
            } else if binding == nil {
                ContentUnavailableView {
                    Label(map.ui("userHub.loadError"), systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(map.ui("userHub.retry")) { perform { await load(expected: expected) } }
                        .buttonStyle(.bordered)
                }
            }
        }
        .navigationTitle(map.ui("locator.binding.title"))
        .interactiveDismissDisabled(busy)
        .task(id: expected) {
            guard expected == account.sessionID, !Task.isCancelled else { return }
            action?.cancel()
            binding = nil
            error = nil
            busy = false
            changingBinding = false
            loadedSession = nil
            readyAfter = nil
            resetBindingInput()
            #if DEBUG
            if LaunchOptions.stage5Panel != nil {
                installFixture(LaunchOptions.locatorFixture ?? .unbound)
                loadedSession = expected
                return
            }
            #endif
            await load(expected: expected)
        }
        .onChange(of: provider) {
            resetBindingInput()
            startBindingCountdown()
            error = nil
        }
        .onDisappear { action?.cancel() }
    }

    @ViewBuilder private func boundSections(_ binding: OEMAPI.BindingSummary, expected: UUID) -> some View {
        @Bindable var locator = locator
        Section {
            Text(binding.nickname ?? binding.roleId ?? "—").font(.headline)
            LabeledContent(map.ui("locator.config.server"), value: binding.serverName ?? "—")
            LabeledContent(map.ui("locator.config.uid")) {
                Text(binding.roleId ?? "—").textSelection(.enabled)
            }
            Button(map.ui("locator.binding.changeBinding")) {
                changingBinding = true
                error = nil
                resetBindingInput()
                startBindingCountdown()
            }
            .disabled(busy)
            Button(map.ui("locator.binding.unlink"), role: .destructive) { perform { await unlink(expected: expected) } }
                .disabled(busy)
        } header: {
            Text(map.ui("locator.config.title")).panelSectionTitle()
        }
        Section {
            OEMRichText(html: map.ui("locator.binding.locateAuthBody"))
            if locator.active {
                Button(map.ui("common.disable")) { locator.stop(map: map) }
                    .disabled(busy)
            } else {
                Button(map.ui("locator.binding.authAndSync")) { perform { await authorize(expected: expected) } }
                    .disabled(busy)
            }
            Toggle(map.ui("locator.config.centerOnPosition"), isOn: $locator.centerOnPosition)
            if locator.active && (preview.active && preview.mode == .region ? locator.viewMode == .detached : !locator.following) {
                Button(map.ui("app.locator.resume")) { locator.resumeFollowing(map: map) }
            }
        } header: {
            Text(map.ui("locator.binding.locateAuth")).panelSectionTitle()
        }
        Section {
            OEMRichText(html: map.ui("locator.config.scopeHint"))
            Toggle(map.ui("locator.config.trackPoints"), isOn: $locator.trackPoints)
            ForEach(["balanced", "gatherSpot", "collection", "manual"], id: \.self) { scope in
                Toggle(isOn: Binding(get: { locator.scopes.contains(scope) }, set: { enabled in
                    if enabled { locator.scopes.insert(scope) } else { locator.scopes.remove(scope) }
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(map.ui("locator.config.scope." + scope + ".title"))
                        OEMRichText(html: map.ui("locator.config.scope." + scope + ".desc"))
                            .panelSupportingText()
                    }
                }
                .disabled(!locator.trackPoints)
            }
        } header: {
            Text(map.ui("locator.config.scopeTitle")).panelSectionTitle()
        } footer: {
            OEMRichText(html: map.ui("locator.config.configNote", map.legalLinks))
                .panelSupportingText()
        }
    }

    @ViewBuilder private func bindingSections(expected: UUID) -> some View {
        Section {
            Picker(map.ui("locator.config.server"), selection: $provider) {
                Text(map.ui("locator.binding.chinaTab")).tag("skland")
                Text(map.ui("locator.binding.globalTab")).tag("skport")
            }
            .pickerStyle(.segmented)
            .disabled(busy)
            OEMRichText(html: map.ui("locator.binding.Step0", ["link": links.official]))
            OEMRichText(html: map.ui("locator.binding.Step1." + provider, ["link": links.api]))
        }
        Section {
            if roles.isEmpty {
                TextField("", text: $tokenInput, prompt: Text(map.ui("locator.binding.Step2")), axis: .vertical)
                    .lineLimit(4...8)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel(map.ui("locator.binding.Step2"))
            } else {
                ForEach(roles) { role in roleRow(role) }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(map.ui("locator.config.title"))
            }
        }
        .disabled(busy)
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = readyAfter.map { max(0, Int(ceil($0.timeIntervalSince(context.date)))) } ?? 5
                Button {
                    perform { await bind(expected: expected) }
                } label: {
                    Text(map.ui(seconds > 0 ? "locator.binding.bindOnlyWithCountdown" : "locator.binding.bindOnly",
                                ["sec": String(seconds)]))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(busy || seconds > 0 || (roles.isEmpty && tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            .listRowBackground(Color.clear)
        } footer: {
            let values = map.legalLinks.merging([
                "link": links.home, "provider": provider == "skland" ? "SKLAND" : "SKPORT"
            ]) { _, value in value }
            OEMRichText(html: map.ui("app.locator.bindingNotice", values))
                .panelSupportingText()
        }
    }

    private func roleRow(_ role: OEMAPI.Role) -> some View {
        let selected = selectedRole == role.id
        let name = role.nickname.isEmpty ? role.roleId : role.nickname
        let server = [role.serverName, role.serverType ?? ""].first { !$0.isEmpty }
            ?? "\(map.ui("locator.config.server")) \(role.serverId)"
        let level = "Lv.\(role.level)"
        let metadata = Group {
            Text(verbatim: server)
            Text(verbatim: level).monospacedDigit()
        }
        return Button {
            selectedRole = role.id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.headline).foregroundStyle(Color.primary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { metadata }
                        VStack(alignment: .leading, spacing: 2) { metadata }
                    }
                    .panelSupportingText()
                }
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: "\(server)\n\(level)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func resetBindingInput() {
        roles = []
        selectedRole = ""
        flowID = ""
        tokenInput = ""
    }

    private func startBindingCountdown() {
        readyAfter = Date().addingTimeInterval(5)
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        action?.cancel()
        action = Task { await work() }
    }

    private func load(expected: UUID) async {
        guard let session = LocatorPanelSession(account, expected: expected), !busy else { return }
        busy = true
        error = nil
        defer {
            if session.matches(account) {
                busy = false
                loadedSession = expected
            }
        }
        do {
            let revision = locator.bindingRevision
            try await session.applyResponse(account) {
                try await OEMAPI.request("binding/v1/endfield/status", expectedUid: session.uid) as OEMAPI.BindingResponse
            } apply: { response in
                if revision == locator.bindingRevision { applyBinding(response.binding) }
                else if let current = locator.bindingSummary { applyBinding(current) }
            }
        } catch {
            // The empty binding state displays a status error with a retry action.
        }
    }

    private func bind(expected: UUID) async {
        guard let session = LocatorPanelSession(account, expected: expected), !busy,
              let readyAfter, Date() >= readyAfter else { return }
        busy = true
        error = nil
        defer { if session.matches(account) { busy = false } }
        do {
            if roles.isEmpty {
                let token = OEMAPI.extractToken(tokenInput)
                guard !token.isEmpty else { error = "locator.errors.tokenRequired"; return }
                let response: OEMAPI.ExchangeRoles
                #if DEBUG
                if LaunchOptions.stage5Panel != nil {
                    response = .init(flowId: "preview-flow", roles: LaunchOptions.fixtureRoles)
                } else {
                    response = try await exchange(token, session: session)
                }
                #else
                response = try await exchange(token, session: session)
                #endif
                guard session.matches(account), !Task.isCancelled else { return }
                tokenInput = ""
                guard !response.roles.isEmpty else { error = "locator.errors.noRole"; return }
                flowID = response.flowId
                roles = response.roles
                selectedRole = (roles.first(where: \.isDefault) ?? roles[0]).id
                if roles.count > 1 { return }
            }
            guard let role = roles.first(where: { $0.id == selectedRole }) else {
                error = "locator.errors.roleRequired"
                return
            }
            #if DEBUG
            if LaunchOptions.stage5Panel != nil {
                applyBinding(.init(bound: true, enabled: false, roleId: role.roleId, serverId: role.serverId,
                                   nickname: role.nickname, serverName: role.serverName))
                resetBindingInput()
                changingBinding = false
                return
            }
            #endif
            try await session.applyResponse(account) {
                try await OEMAPI.post("binding/v1/endfield/bind-role",
                                      payload: OEMAPI.BindRole(flowId: flowID, serverId: role.serverId, roleId: role.roleId,
                                                               expectedUid: session.uid)) as OEMAPI.BindingResponse
            } apply: { response in
                applyBinding(response.binding)
                resetBindingInput()
                changingBinding = false
            }
        } catch {
            if session.matches(account), !Task.isCancelled { self.error = "locator.errors.bindingFailed" }
        }
    }

    private func exchange(_ token: String, session: LocatorPanelSession) async throws -> OEMAPI.ExchangeRoles {
        try await session.response(account) {
            try await OEMAPI.request("binding/v1/endfield/exchange-token", method: "POST",
                                     body: ["provider": provider, "token": token, "expectedUid": session.uid])
        }
    }

    private func applyBinding(_ binding: OEMAPI.BindingSummary) {
        self.binding = binding
        if binding.bound {
            readyAfter = nil
        } else {
            startBindingCountdown()
        }
        locator.updateBinding(binding, map: map, account: account)
    }

    private func unlink(expected: UUID) async {
        guard let session = LocatorPanelSession(account, expected: expected), !busy else { return }
        busy = true
        error = nil
        defer { if session.matches(account) { busy = false } }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            installFixture(.unbound)
            resetBindingInput()
            return
        }
        #endif
        do {
            try await session.applyResponse(account) {
                try await OEMAPI.request("binding/v1/endfield/unlink", method: "POST", body: [:]) as OEMAPI.BindingResponse
            } apply: { response in
                applyBinding(response.binding)
                resetBindingInput()
            }
        } catch {
            if session.matches(account), !Task.isCancelled { self.error = "locator.errors.unlinkFailed" }
        }
    }

    private func authorize(expected: UUID) async {
        guard let session = LocatorPanelSession(account, expected: expected), !busy,
              let binding = locator.bindingSummary ?? binding, let roleID = binding.roleId, let serverID = binding.serverId else { return }
        busy = true
        error = nil
        defer { if session.matches(account) { busy = false } }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            locator.startFixture(map: map)
            map.panel = nil
            return
        }
        #endif
        do {
            let revision = locator.bindingRevision
            let target = OEMAPI.PolicyTarget(provider: binding.provider, serverId: serverID, roleId: roleID,
                                             bindingVersion: binding.bindingVersion)
            let response: OEMAPI.BindingResponse = try await session.response(account) {
                try await OEMAPI.post("locator/agree-policy", payload: target)
            }
            let confirmed = response.binding
            guard locator.bindingRevision == revision, confirmed.active,
                  confirmed.roleId == roleID, confirmed.serverId == serverID,
                  binding.provider == nil || binding.provider == confirmed.provider,
                  binding.bindingVersion == nil || binding.bindingVersion == confirmed.bindingVersion else {
                throw LocatorState.BindingChanged()
            }
            locator.start(map: map, account: account, summary: confirmed)
            map.panel = nil
        } catch {
            if session.matches(account), !Task.isCancelled { self.error = "locator.errors.authorizationFailed" }
        }
    }

    #if DEBUG
    private func installFixture(_ fixture: LaunchOptions.LocatorFixture) {
        let bound = fixture == .bound || fixture == .active
        let role = bound ? LaunchOptions.fixtureRoles.first : nil
        applyBinding(.init(bound: bound, enabled: fixture == .active, roleId: role?.roleId, serverId: role?.serverId,
                           nickname: role?.nickname, serverName: role?.serverName))
        if fixture == .roles {
            roles = LaunchOptions.fixtureRoles
            flowID = "preview-flow"
            selectedRole = roles[0].id
        }
        if fixture == .active { locator.startFixture(map: map) }
    }
    #endif
}

@MainActor struct LocatorPanelSession {
    private let id: UUID
    let uid: String

    init?(_ account: AccountState, expected: UUID) {
        guard account.sessionID == expected, let uid = account.user?.uid, !Task.isCancelled else { return nil }
        id = expected
        self.uid = uid
    }

    func matches(_ account: AccountState) -> Bool {
        account.sessionID == id && account.user?.uid == uid
    }

    func response<T>(_ account: AccountState, operation: () async throws -> T) async throws -> T {
        guard matches(account), !Task.isCancelled else { throw CancellationError() }
        let value = try await account.withSession(expected: id, operation: operation)
        guard matches(account), !Task.isCancelled else { throw CancellationError() }
        return value
    }

    func applyResponse<T>(_ account: AccountState, operation: () async throws -> T, apply: (T) -> Void) async throws {
        let value = try await response(account, operation: operation)
        guard matches(account), !Task.isCancelled else { throw CancellationError() }
        apply(value)
    }
}
