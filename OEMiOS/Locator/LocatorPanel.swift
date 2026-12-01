import SwiftUI
import UIKit

struct LocatorPanel: View {
    @Environment(LocatorState.self) private var locator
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
    @State private var bindingLoaded = false
    @State private var changingBinding = false
    @State private var readyAfter = Date().addingTimeInterval(5)

    private var links: [String: String] {
        provider == "skland"
            ? ["home": "https://www.skland.com", "official": "https://endfield.hypergryph.com", "api": "https://web-api.hypergryph.com/account/info/hg"]
            : ["home": "https://www.skport.com", "official": "https://endfield.gryphline.com", "api": "https://web-api.gryphline.com/cookie_store/account_token"]
    }
    var body: some View {
        let expected = account.sessionID
        Form {
            if account.user == nil {
                EmptyView()
            } else if !bindingLoaded {
                if busy { ProgressView() }
            } else if let binding, binding.bound, !changingBinding {
                Section(map.ui("locator.config.title")) {
                    Text(binding.nickname ?? binding.roleId ?? "—").font(.headline)
                    LabeledContent(map.ui("locator.config.server"), value: binding.serverName ?? "—")
                    LabeledContent(map.ui("locator.config.uid"), value: binding.roleId ?? "—")
                    Button(map.ui("locator.binding.changeBinding")) { changingBinding = true; readyAfter = Date().addingTimeInterval(5) }
                    Button(map.ui("locator.binding.unlink"), role: .destructive) { Task { await unlink(expected: expected) } }.disabled(busy)
                }
                Section(map.ui("locator.binding.locateAuth")) {
                    OEMRichText(html: map.ui("locator.binding.locateAuthBody"))
                    if locator.active {
                        Button(map.ui("common.disable")) { locator.stop(map: map) }
                    } else {
                        Button(map.ui("locator.binding.authAndSync")) { Task { await authorize(expected: expected) } }.disabled(busy)
                    }
                    OEMToggle(label: map.ui("locator.config.centerOnPosition"), enabled: Binding(get: { locator.centerOnPosition }, set: { locator.centerOnPosition = $0 }))
                    if locator.active && !locator.following {
                        Button(map.ui("app.locator.resume")) { locator.resumeFollowing(map: map) }
                    }
                }
                Section(map.ui("locator.config.scopeTitle")) {
                    OEMRichText(html: map.ui("locator.config.scopeHint"))
                    OEMToggle(label: map.ui("locator.config.trackPoints"), enabled: Binding(get: { locator.trackPoints }, set: { locator.trackPoints = $0 }))
                    ForEach(["balanced", "gatherSpot", "collection", "manual"], id: \.self) { scope in
                        Toggle(isOn: Binding(get: { locator.scopes.contains(scope) }, set: { enabled in
                            if enabled { locator.scopes.insert(scope) } else { locator.scopes.remove(scope) }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(map.ui("locator.config.scope." + scope + ".title"))
                                OEMRichText(html: map.ui("locator.config.scope." + scope + ".desc")).font(.caption)
                            }
                        }.disabled(!locator.trackPoints)
                    }
                }
                OEMRichText(html: map.ui("locator.config.configNote", map.legalLinks)).font(.footnote)
            } else {
                Section {
                    Picker(map.ui("locator.config.server"), selection: $provider) {
                        Text(map.ui("locator.binding.chinaTab")).tag("skland")
                        Text(map.ui("locator.binding.globalTab")).tag("skport")
                    }.pickerStyle(.segmented).disabled(busy)
                    OEMRichText(html: map.ui("locator.binding.Step0", ["link": links["official"]!]))
                    OEMRichText(html: map.ui("locator.binding.Step1." + provider, ["link": links["api"]!]))
                    Text(map.ui("locator.binding.Step2"))
                }
                Section {
                    if roles.isEmpty {
                        TextEditor(text: $tokenInput).font(.system(.body, design: .monospaced))
                            .frame(minHeight: 100).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel(map.ui("locator.binding.Step2"))
                    } else {
                        Picker(map.ui("locator.config.title"), selection: $selectedRole) {
                            ForEach(roles) { role in
                                Text("\(role.nickname) · \(role.serverName) · Lv.\(role.level)").tag(role.id)
                            }
                        }.pickerStyle(.inline)
                    }
                }
                Section {
                    OEMRichText(html: map.ui("locator.binding.premise", ["link": links["home"]!, "provider": provider == "skland" ? "SKLAND" : "SKPORT"]))
                    Text(map.ui("locator.binding.docsLead"))
                    OEMRichText(html: map.ui("locator.binding.docsLinks", map.legalLinks))
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let seconds = max(0, Int(ceil(readyAfter.timeIntervalSince(context.date))))
                        Button(map.ui(seconds > 0 ? "locator.binding.bindOnlyWithCountdown" : "locator.binding.bindOnly", ["sec": String(seconds)])) {
                            Task { await bind(expected: expected) }
                        }.disabled(busy || seconds > 0 || (roles.isEmpty && tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
            }
            if busy { ProgressView() }
            if let error { Text(map.message(error)).foregroundStyle(.red) }
        }
        .navigationTitle(map.ui("locator.binding.title"))
        .interactiveDismissDisabled(busy)
        .task(id: expected) {
            guard expected == account.sessionID, !Task.isCancelled else { return }
            bindingLoaded = false; binding = nil; roles = []; selectedRole = ""; flowID = ""; tokenInput = ""; busy = false; error = nil; changingBinding = false
            await load(expected: expected)
        }
        .onChange(of: provider) { roles = []; selectedRole = ""; flowID = ""; tokenInput = ""; readyAfter = Date().addingTimeInterval(5) }
    }
    private func load(expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard let uid = account.user?.uid else { binding = nil; return }
        let owner = expected
        busy = true
        defer { if account.sessionID == owner { busy = false } }
        do {
            let response: OEMAPI.BindingResponse = try await account.withSession(expected: owner) {
                try await OEMAPI.request("binding/v1/endfield/status")
            }
            guard account.sessionID == owner, account.user?.uid == uid, !Task.isCancelled else { return }
            binding = response.binding
            bindingLoaded = true
        } catch { return }
    }
    private func bind(expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard let uid = account.user?.uid, !busy else { return }
        let owner = expected
        busy = true
        error = nil
        defer { if account.sessionID == owner { busy = false } }
        do {
            if roles.isEmpty {
                let token = OEMAPI.extractToken(tokenInput)
                guard !token.isEmpty else { error = map.ui("locator.errors.tokenRequired"); return }
                let response: OEMAPI.ExchangeRoles = try await account.withSession(expected: owner) {
                    try await OEMAPI.request("binding/v1/endfield/exchange-token", method: "POST", body: ["provider": provider, "token": token])
                }
                guard account.sessionID == owner, account.user?.uid == uid else { return }
                tokenInput = ""
                guard !response.roles.isEmpty else { error = map.ui("locator.errors.noRole"); return }
                flowID = response.flowId
                roles = response.roles
                selectedRole = (roles.first(where: \.isDefault) ?? roles[0]).id
                if roles.count > 1 { return }
            }
            guard let role = roles.first(where: { $0.id == selectedRole }) else { error = map.ui("locator.errors.roleRequired"); return }
            let response: OEMAPI.BindingResponse = try await account.withSession(expected: owner) {
                try await OEMAPI.post("binding/v1/endfield/bind-role", payload: OEMAPI.BindRole(flowId: flowID, serverId: role.serverId, roleId: role.roleId))
            }
            guard account.sessionID == owner, account.user?.uid == uid else { return }
            binding = response.binding
            roles = []; flowID = ""; selectedRole = ""; changingBinding = false
        } catch { return }
    }
    private func unlink(expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard let uid = account.user?.uid else { return }
        let owner = expected
        busy = true
        defer { if account.sessionID == owner { busy = false } }
        do {
            let response: OEMAPI.BindingResponse = try await account.withSession(expected: owner) {
                try await OEMAPI.request("binding/v1/endfield/unlink", method: "POST", body: [:])
            }
            guard account.sessionID == owner, account.user?.uid == uid else { return }
            binding = response.binding
            locator.stop(map: map)
        } catch { return }
    }
    private func authorize(expected: UUID) async {
        guard expected == account.sessionID, !Task.isCancelled else { return }
        guard let uid = account.user?.uid, let binding, let roleID = binding.roleId, let serverID = binding.serverId else { return }
        let owner = expected
        busy = true
        defer { if account.sessionID == owner { busy = false } }
        do {
            let _: OEMAPI.Empty = try await account.withSession(expected: owner) {
                try await OEMAPI.request("locator/agree-policy", method: "POST", body: ["roleId": roleID, "serverId": String(serverID)])
            }
            guard account.sessionID == owner, account.user?.uid == uid else { return }
            locator.start(map: map, account: account)
            map.panel = nil
        } catch { return }
    }
}
