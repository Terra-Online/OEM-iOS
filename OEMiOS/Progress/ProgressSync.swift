import Foundation
import Observation
import Network

@MainActor @Observable final class ProgressSync {
    enum Choice: String, CaseIterable { case local, cloud, merge }
    enum Namespace: String, Codable, CaseIterable {
        case markers, archives
        var path: String { self == .markers ? "progress/v1" : "progress/v1/archive" }
        var hashKey: String { self == .markers ? "markerIndexHash" : "archiveIndexHash" }
        var idsKey: String { self == .markers ? "pointIds" : "archiveIds" }
        var setKey: String { self == .markers ? "setPointIds" : "setArchiveIds" }
        var clearKey: String { self == .markers ? "clearPointIds" : "clearArchiveIds" }
    }
    struct State: Codable, Equatable {
        var revision: String
        var hash: String
        var ids: Set<String>
        var updatedAt: Int64?
    }
    struct Snapshot: Equatable {
        var points: Set<String>
        var archives: Set<String>
    }
    struct Conflict {
        enum Source { case cloud, official }
        let source: Source
        let local: Snapshot
        let remote: Snapshot
        let remoteUpdatedAt: Int64?
        var official: OfficialSelection?
        var mergedCount: Int { local.points.union(remote.points).count + local.archives.union(remote.archives).count }
    }
    private struct Manifest: Decodable {
        let archiveIndexHash: String
        let archiveIds: [String]
    }
    struct Pending: Codable, Equatable {
        let namespace: Namespace
        let base: State
        let target: Set<String>
        let mutationID: String
        let updatedAt: Int64
        let payload: Data
    }
    private struct Wire: Decodable {
        struct Progress: Decodable {
            let revision: String
            let markerIndexHash: String?
            let archiveIndexHash: String?
            let pointIds: [String]?
            let retainedPointIds: [String]?
            let archiveIds: [String]?
            let updatedAt: Int64?
            func state(fallback: Set<String> = []) -> State {
                let ids = pointIds.map { Set($0).union(retainedPointIds ?? []) } ?? archiveIds.map(Set.init) ?? fallback.union(retainedPointIds ?? [])
                return State(revision: revision, hash: markerIndexHash ?? archiveIndexHash ?? "", ids: ids, updatedAt: updatedAt)
            }
        }
        let progress: Progress
    }
    private struct Official: Decodable {
        let pointIds: [String]
        let timestamp: String?
        let binding: OEMAPI.BindingSummary?
    }
    struct OfficialSelection {
        let uid: String
        let binding: OEMAPI.BindingSummary
        let locator: LocatorState
        let revision: Int

        @MainActor func checkCurrent() throws {
            guard locator.bindingRevision == revision, locator.bindingSummary?.matches(binding) == true else {
                throw LocatorState.BindingChanged()
            }
        }
    }
    private enum NeedsChoice: Error { case manifest }
    var busy = false
    var status = ""
    var error: String?
    var conflict: Conflict?
    var lastSyncedAt: Date?
    private let defaults: UserDefaults
    private var operation: UUID?
    private var conflictSession: UUID?
    private var scheduled: Task<Void, Never>?
    private var dirtySince: Date?
    private var dirtyChanges = 0
    private var monitor: NWPathMonitor?
    private var automaticEpoch = UUID()
    private var lastPathSatisfied: Bool?
    private var resumeAfterOperation = false
    private var preferenceRevision = 0
    private var observedSession: UUID?
    private var archiveManifest: Manifest?
    private let archiveManifestURL: URL?

    init(defaults: UserDefaults = .standard, archiveManifestURL: URL? = nil) { self.defaults = defaults; self.archiveManifestURL = archiveManifestURL }
    func resetSession() {
        operation = nil; conflictSession = nil; conflict = nil
        busy = false; status = ""; error = nil; lastSyncedAt = nil
        stopAutomaticWork()
        observedSession = nil
        // Keep pending records account/environment-scoped for exact replay after login.
    }
    func automaticSync(for account: AccountState) -> Bool {
        _ = preferenceRevision
        guard let uid = account.user?.uid else { return true }
        return defaults.object(forKey: automaticKey(uid)) as? Bool ?? true
    }
    func setAutomaticSync(_ enabled: Bool, map: MapState, account: AccountState) {
        guard let uid = account.user?.uid, enabled != automaticSync(for: account) else { return }
        defaults.set(enabled, forKey: automaticKey(uid))
        preferenceRevision += 1
        if enabled { resume(map: map, account: account) }
        else { stopAutomaticWork() }
    }
    private func stopAutomaticWork() {
        automaticEpoch = UUID()
        resumeAfterOperation = false
        scheduled?.cancel(); scheduled = nil; dirtySince = nil; dirtyChanges = 0
        monitor?.cancel(); monitor = nil; lastPathSatisfied = nil
    }
    private func canRunAutomatically(_ account: AccountState, session: UUID, epoch: UUID) -> Bool {
        account.sessionID == session && observedSession == session && automaticEpoch == epoch && automaticSync(for: account)
    }
    func resume(map: MapState, account: AccountState) {
        prepareSession(account)
        guard let user = account.user, !user.needsProfileSetup, automaticSync(for: account) else { return }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil { return }
        #endif
        let owner = account.sessionID
        let epoch = automaticEpoch
        if monitor == nil {
            let monitor = NWPathMonitor(); self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak map, weak account] path in
                let satisfied = path.status == .satisfied
                Task { @MainActor in
                    guard let self, let map, let account,
                          self.canRunAutomatically(account, session: owner, epoch: epoch) else { return }
                    let recovered = self.lastPathSatisfied == false && satisfied
                    self.lastPathSatisfied = satisfied
                    guard recovered else { return }
                    if self.busy {
                        self.resumeAfterOperation = true
                    } else {
                        await self.synchronize(map: map, account: account)
                    }
                }
            }
            monitor.start(queue: DispatchQueue(label: "oem.progress.reachability"))
        }
        if busy {
            resumeAfterOperation = true
            return
        }
        enqueueResume(map: map, account: account)
    }
    private func enqueueResume(map: MapState, account: AccountState) {
        let owner = account.sessionID
        let epoch = automaticEpoch
        Task {
            guard canRunAutomatically(account, session: owner, epoch: epoch) else { return }
            await synchronize(map: map, account: account)
        }
    }
    private func finishOperation(map: MapState, account: AccountState, uid: String, session: UUID, token: UUID) {
        guard operation == token, account.sessionID == session, account.user?.uid == uid else { return }
        busy = false
        if resumeAfterOperation {
            resumeAfterOperation = false
            enqueueResume(map: map, account: account)
        }
    }
    private func prepareSession(_ account: AccountState) {
        if observedSession != account.sessionID {
            resetSession()
            observedSession = account.sessionID
        }
    }
    func localDidChange(map: MapState, account: AccountState) {
        prepareSession(account)
        let session = account.sessionID
        let epoch = automaticEpoch
        guard let user = account.user, !user.needsProfileSetup, conflict == nil,
              canRunAutomatically(account, session: session, epoch: epoch) else { return }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil { return }
        #endif
        dirtySince = dirtySince ?? Date(); dirtyChanges += 1
        scheduled?.cancel()
        let age = Date().timeIntervalSince(dirtySince!)
        let wait = dirtyChanges >= 10 ? 0 : min(2, max(0, 60 - age))
        scheduled = Task { [weak self, weak map, weak account] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self, let map, let account,
                  self.canRunAutomatically(account, session: session, epoch: epoch) else { return }
            if self.busy {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard self.canRunAutomatically(account, session: session, epoch: epoch) else { return }
                self.localDidChange(map: map, account: account); return
            }
            // Disabling the preference cancels timers only. Once the operation
            // starts it must finish persisting the result of any sent mutation.
            self.scheduled = nil
            await self.synchronize(map: map, account: account)
        }
    }
    func synchronize(map: MapState, account: AccountState, merging: Bool = false) async {
        prepareSession(account)
        if merging { await resolve(.merge, map: map, account: account); return }
        guard conflict == nil else { return }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            lastSyncedAt = LaunchOptions.fixtureNow
            status = map.ui("sync.already")
            return
        }
        #endif
        await run(map: map, account: account, choice: nil)
    }
    func resolve(_ choice: Choice, map: MapState, account: AccountState) async {
        guard !busy, let conflict, conflictSession == account.sessionID else { return }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            let snapshot = choice == .cloud ? conflict.remote : conflict.local
            map.replaceCollected(choice == .merge ? conflict.local.points.union(conflict.remote.points) : snapshot.points)
            map.replaceReadArchives(choice == .merge ? conflict.local.archives.union(conflict.remote.archives) : snapshot.archives)
            dismissConflict()
            await synchronize(map: map, account: account)
            return
        }
        #endif
        if conflict.source == .official {
            guard let selection = conflict.official, selection.uid == account.user?.uid,
                  account.user?.needsProfileSetup == false else { return }
            let session = account.sessionID, token = UUID()
            operation = token; busy = true; error = nil
            do {
                defer { finishOperation(map: map, account: account, uid: selection.uid, session: session, token: token) }
                try selection.checkCurrent()
                _ = try await selection.locator.refreshBinding(map: map, account: account)
                try check(account, uid: selection.uid, session: session, token: token)
                guard self.conflict?.source == .official else { return }
                try selection.checkCurrent()
                let chosen = Self.choose(choice, local: map.collected, remote: conflict.remote.points, known: Set(map.catalog.progress?.pointIds ?? []))
                dismissConflict()
                map.replaceCollected(chosen)
            } catch {
                reportOfficial(error, account: account, uid: selection.uid, session: session, token: token, map: map)
                return
            }
            await run(map: map, account: account, choice: nil)
        } else { await run(map: map, account: account, choice: choice) }
    }
    func dismissConflict() { conflict = nil; conflictSession = nil }
    func importOfficial(map: MapState, account: AccountState, locator: LocatorState) async {
        prepareSession(account)
        guard !busy, let user = account.user, !user.needsProfileSetup else { return }
        #if DEBUG
        if LaunchOptions.stage5Panel != nil {
            installFixture(.conflict, map: map, account: account, source: .official)
            return
        }
        #endif
        let uid = user.uid
        let session = account.sessionID, token = UUID()
        if conflict?.source == .official { dismissConflict() }
        operation = token; busy = true; error = nil
        defer { finishOperation(map: map, account: account, uid: uid, session: session, token: token) }
        do {
            let binding = try await locator.refreshBinding(map: map, account: account)
            try check(account, uid: uid, session: session, token: token)
            guard binding.active, binding.provider != nil, let version = binding.bindingVersion else {
                throw LocatorState.BindingChanged()
            }
            let selection = OfficialSelection(uid: uid, binding: binding, locator: locator, revision: locator.bindingRevision)
            try selection.checkCurrent()
            let official: Official = try await account.withSession(expected: session) {
                try await OEMAPI.request("sync/v1/official", query: [URLQueryItem(name: "expectedVersion", value: String(version))])
            }
            try check(account, uid: uid, session: session, token: token)
            guard official.binding?.matches(binding) == true else { throw LocatorState.BindingChanged() }
            try selection.checkCurrent()
            _ = try await locator.refreshBinding(map: map, account: account)
            try check(account, uid: uid, session: session, token: token)
            try selection.checkCurrent()
            let updatedAt = official.timestamp.flatMap {
                try? Date.ISO8601FormatStyle(includingFractionalSeconds: $0.contains(".")).parse($0)
            }
            conflict = Conflict(source: .official, local: snapshot(map),
                                remote: Snapshot(points: Self.normalize(Set(official.pointIds)), archives: map.readArchives),
                                remoteUpdatedAt: updatedAt.map { Int64($0.timeIntervalSince1970 * 1000) }, official: selection)
            conflictSession = session; status = map.ui("sync.dataConflict")
        } catch { reportOfficial(error, account: account, uid: uid, session: session, token: token, map: map) }
    }
    private func reportOfficial(_ failure: Error, account: AccountState, uid: String, session: UUID, token: UUID, map: MapState) {
        guard account.user?.uid == uid, account.sessionID == session, operation == token else { return }
        let code = (failure as? OEMAPI.Failure)?.code
        if failure is LocatorState.BindingChanged || code == "ENDFIELD_BINDING_VERSION_CONFLICT" ||
            code == "ENDFIELD_BINDING_NOT_FOUND" || code == "ENDFIELD_BINDING_DISABLED" || code == "ENDFIELD_BINDING_ACCOUNT_MISMATCH" {
            if conflict?.source == .official { dismissConflict() }
            status = map.ui("locator.errors.officialMarksBindingChanged")
            error = status
        } else {
            report(failure, account: account, uid: uid, session: session, token: token, map: map)
        }
    }
    private func run(map: MapState, account: AccountState, choice: Choice?) async {
        guard !busy, let user = account.user, !user.needsProfileSetup, let marker = map.catalog.progress else { return }
        let uid = user.uid
        let session = account.sessionID, token = UUID()
        operation = token; busy = true; error = nil; status = map.ui("common.loading")
        var activeNamespace: Namespace?
        defer { finishOperation(map: map, account: account, uid: uid, session: session, token: token) }
        do {
            try await account.withSession(expected: session) {
                let archive = try archives()
                let manifests: [Namespace: (String, [String])] = [.markers: (marker.markerIndexHash, marker.pointIds), .archives: (archive.archiveIndexHash, archive.archiveIds)]
                var remotes: [Namespace: State] = [:], baselines: [Namespace: State] = [:]
                try migrateLegacy(uid: uid)
                for ns in Namespace.allCases {
                    activeNamespace = ns
                    try check(account, uid: uid, session: session, token: token)
                    let manifest = manifests[ns]!
                    try await register(ns, hash: manifest.0, ids: manifest.1)
                    try check(account, uid: uid, session: session, token: token)
                    let owns = ns == .markers ? map.progressOwner == uid : map.archiveProgressOwner == uid
                    if owns { baselines[ns] = try read(State.self, key: key(uid, ns)) }
                    if let pending = try read(Pending.self, key: key(uid, ns) + ".pending") {
                        if pending.base.hash != manifest.0 {
                            // Do not silently drop an uncertain write after a manifest upgrade.
                            // The current remote state must be shown and explicitly reconciled.
                            if choice == nil { throw NeedsChoice.manifest }
                            defaults.removeObject(forKey: key(uid, ns) + ".pending")
                        } else {
                            let ack: Wire = try await OEMAPI.request(ns.path + "/sync", method: "POST", encodedBody: pending.payload)
                            try check(account, uid: uid, session: session, token: token)
                            let base = ack.progress.state(fallback: pending.target)
                            try save(base, key: key(uid, ns)); if owns { baselines[ns] = base }
                            defaults.removeObject(forKey: key(uid, ns) + ".pending")
                        }
                    }
                    remotes[ns] = try await fetch(ns, hash: manifest.0)
                    try check(account, uid: uid, session: session, token: token)
                }
                let before = snapshot(map)
                var desired: [Namespace: Set<String>] = [:]
                var needsChoice = false
                for ns in Namespace.allCases {
                    let local = ns == .markers ? before.points : before.archives
                    let remote = remotes[ns]!, known = Set(manifests[ns]!.1)
                    let localOwner = ns == .markers ? map.progressOwner : map.archiveProgressOwner
                    if choice == nil, let localOwner, localOwner != uid, !local.isEmpty, local != remote.ids { needsChoice = true }
                    if let choice { desired[ns] = Self.choose(choice, local: local, remote: remote.ids, known: known) }
                    else if let base = baselines[ns] {
                        if remote.revision != base.revision && local != base.ids && local != remote.ids { needsChoice = true }
                        desired[ns] = Self.choose(local == base.ids ? .cloud : .local, local: local, remote: remote.ids, known: known)
                    } else {
                        if !local.isEmpty && !remote.ids.isEmpty && local != remote.ids { needsChoice = true }
                        desired[ns] = Self.choose(local.isEmpty ? .cloud : .local, local: local, remote: remote.ids, known: known)
                    }
                }
                if needsChoice { present(remotes, local: before, session: session, map: map); return }
                conflict = nil; conflictSession = nil
                for ns in Namespace.allCases {
                    activeNamespace = ns
                    try check(account, uid: uid, session: session, token: token)
                    let baseline = remotes[ns]!, target = desired[ns]!
                    let original = ns == .markers ? before.points : before.archives
                    let current = ns == .markers ? map.collected : map.readArchives
                    apply(Self.rebase(target: target, original: original, current: current), namespace: ns, map: map, uid: uid)
                    if let pending = try Self.pending(namespace: ns, base: baseline, target: target) {
                        try save(baseline, key: key(uid, ns))
                        try save(pending, key: key(uid, ns) + ".pending")
                        let ack: Wire = try await OEMAPI.request(ns.path + "/sync", method: "POST", encodedBody: pending.payload)
                        try check(account, uid: uid, session: session, token: token)
                        try save(ack.progress.state(fallback: pending.target), key: key(uid, ns))
                        defaults.removeObject(forKey: key(uid, ns) + ".pending")
                        // A metadata-only/replayed ack is not a fresh remote snapshot.
                        let fresh = try await fetch(ns, hash: manifests[ns]!.0)
                        try check(account, uid: uid, session: session, token: token)
                        if fresh.ids != target {
                            remotes[ns] = fresh
                            present(remotes, local: snapshot(map), session: session, map: map); return
                        }
                        try save(fresh, key: key(uid, ns))
                    } else { try save(baseline, key: key(uid, ns)) }
                }
                lastSyncedAt = Date(); status = map.ui("sync.already"); dirtySince = nil; dirtyChanges = 0
                if map.collected != desired[.markers] || map.readArchives != desired[.archives] { localDidChange(map: map, account: account) }
            }
        } catch let failure as OEMAPI.Failure where failure.status == 409 {
            await recoverConflict(map: map, account: account, uid: uid, session: session, token: token, discardPending: activeNamespace)
        } catch is NeedsChoice {
            await recoverConflict(map: map, account: account, uid: uid, session: session, token: token, discardPending: nil)
        } catch { report(error, account: account, uid: uid, session: session, token: token, map: map) }
    }
    private func recoverConflict(map: MapState, account: AccountState, uid: String, session: UUID, token: UUID, discardPending: Namespace?) async {
        do {
            try await account.withSession(expected: session) {
                try check(account, uid: uid, session: session, token: token)
                guard let marker = map.catalog.progress else { return }
                let archive = try archives()
                var states: [Namespace: State] = [:]
                for ns in Namespace.allCases {
                    let hash = ns == .markers ? marker.markerIndexHash : archive.archiveIndexHash
                    let ids = ns == .markers ? marker.pointIds : archive.archiveIds
                    try await register(ns, hash: hash, ids: ids)
                    try check(account, uid: uid, session: session, token: token)
                    states[ns] = try await fetch(ns, hash: hash)
                    try check(account, uid: uid, session: session, token: token)
                }
                if let ns = discardPending { defaults.removeObject(forKey: key(uid, ns) + ".pending") }
                present(states, local: snapshot(map), session: session, map: map)
            }
        } catch { report(error, account: account, uid: uid, session: session, token: token, map: map) }
    }
    private func check(_ account: AccountState, uid: String, session: UUID, token: UUID) throws {
        guard account.user?.uid == uid, account.sessionID == session, operation == token, !Task.isCancelled else { throw CancellationError() }
    }
    private func report(_ failure: Error, account: AccountState, uid: String, session: UUID, token: UUID, map: MapState) {
        guard account.user?.uid == uid, account.sessionID == session, operation == token else { return }
        guard !(failure is CancellationError), (failure as? URLError)?.code != .cancelled else { status = ""; return }
        error = failure.localizedDescription; status = map.ui("sync.failed", ["reason": failure.localizedDescription])
    }
    private func snapshot(_ map: MapState) -> Snapshot { Snapshot(points: Self.normalize(map.collected), archives: Self.normalize(map.readArchives)) }
    private func present(_ states: [Namespace: State], local: Snapshot, session: UUID, map: MapState) {
        conflict = Conflict(source: .cloud, local: local,
                            remote: Snapshot(points: states[.markers]?.ids ?? [], archives: states[.archives]?.ids ?? []),
                            remoteUpdatedAt: states.values.compactMap(\.updatedAt).max())
        conflictSession = session; status = map.ui("sync.dataConflict")
    }
    private func apply(_ ids: Set<String>, namespace: Namespace, map: MapState, uid: String) {
        if namespace == .markers { map.replaceCollected(ids); map.progressOwner = uid }
        else { map.replaceReadArchives(ids); map.archiveProgressOwner = uid }
    }
    private func archives() throws -> Manifest {
        if let archiveManifest { return archiveManifest }
        guard let url = archiveManifestURL ?? Bundle.main.url(forResource: "archive-progress", withExtension: "json", subdirectory: "Assets") else { throw CocoaError(.fileNoSuchFile) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        archiveManifest = manifest; return manifest
    }
    private func register(_ ns: Namespace, hash: String, ids: [String]) async throws {
        let data = try JSONSerialization.data(withJSONObject: [ns.hashKey: hash, ns.idsKey: ids], options: [.sortedKeys])
        let _: OEMAPI.Empty = try await OEMAPI.request(ns.path + "/manifest", method: "POST", encodedBody: data)
    }
    private func fetch(_ ns: Namespace, hash: String) async throws -> State {
        let response: Wire = try await OEMAPI.request(ns.path + "/state", query: [URLQueryItem(name: ns.hashKey, value: hash)])
        return response.progress.state()
    }
    private func key(_ uid: String, _ ns: Namespace) -> String { "progressSync.v2." + OEMAPI.base.absoluteString + "." + uid + "." + ns.rawValue }
    private func automaticKey(_ uid: String) -> String {
        let url = OEMAPI.base
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let host = url.host?.lowercased() ?? ""
        return "progressSync.automatic.\(scheme)://\(host):\(port).\(uid)"
    }
    #if DEBUG
    func installFixture(_ mode: LaunchOptions.ProgressFixture, map: MapState, account: AccountState,
                        source: Conflict.Source = .cloud) {
        prepareSession(account)
        lastSyncedAt = LaunchOptions.fixtureNow.addingTimeInterval(-300)
        if mode == .conflict {
            let points = map.catalog.progress?.pointIds ?? []
            conflict = Conflict(source: source,
                                local: .init(points: Set(points.prefix(3)), archives: ["preview-archive-1"]),
                                remote: .init(points: Set(points.dropFirst(2).prefix(4)),
                                              archives: source == .official ? ["preview-archive-1"] : ["preview-archive-2"]),
                                remoteUpdatedAt: Int64(LaunchOptions.fixtureNow.addingTimeInterval(-7200).timeIntervalSince1970 * 1000))
            conflictSession = account.sessionID
            status = map.ui("sync.dataConflict")
        } else {
            status = map.ui("sync.already")
        }
    }
    #endif
    private func read<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }
    private func save<T: Encodable>(_ value: T, key: String) throws { defaults.set(try JSONEncoder().encode(value), forKey: key) }
    private func migrateLegacy(uid: String) throws {
        struct OldState: Decodable { let revision: String; let markerIndexHash: String; let pointIds: [String]; let retainedPointIds: [String]? }
        struct OldMutation: Decodable { let clientMutationId: String; let setPointIds: [String]; let clearPointIds: [String]; let updatedAt: Int64 }
        let oldKey = "progressSync." + uid
        // Legacy writes only targeted production. Never replay them into local development.
        guard OEMAPI.base.host == "api.opendfieldmap.org", defaults.data(forKey: key(uid, .markers)) == nil,
              let old = try read(OldState.self, key: oldKey) else { return }
        let base = State(revision: old.revision, hash: old.markerIndexHash, ids: Set(old.pointIds + (old.retainedPointIds ?? [])), updatedAt: nil)
        let oldMutation = try read(OldMutation.self, key: oldKey + ".pending")
        if let mutation = oldMutation, let raw = defaults.data(forKey: oldKey + ".pending") {
            let target = base.ids.union(mutation.setPointIds).subtracting(mutation.clearPointIds)
            try save(Pending(namespace: .markers, base: base, target: target, mutationID: mutation.clientMutationId, updatedAt: mutation.updatedAt, payload: raw), key: key(uid, .markers) + ".pending")
        }
        try save(base, key: key(uid, .markers))
        defaults.removeObject(forKey: oldKey); defaults.removeObject(forKey: oldKey + ".pending")
    }
    nonisolated static func normalize(_ ids: Set<String>) -> Set<String> {
        Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }
    nonisolated static func choose(_ choice: Choice, local: Set<String>, remote: Set<String>, known: Set<String>) -> Set<String> {
        let local = normalize(local), remote = normalize(remote), known = normalize(known)
        let retained = local.union(remote).subtracting(known)
        switch choice {
        case .local: return local.union(retained)
        case .cloud: return remote.union(retained)
        case .merge: return local.union(remote)
        }
    }
    nonisolated static func rebase(target: Set<String>, original: Set<String>, current: Set<String>) -> Set<String> {
        let target = normalize(target), original = normalize(original), current = normalize(current)
        return target.union(current.subtracting(original)).subtracting(original.subtracting(current))
    }
    nonisolated static func pending(namespace: Namespace, base: State, target: Set<String>) throws -> Pending? {
        let set = target.subtracting(base.ids).sorted(), clear = base.ids.subtracting(target).sorted()
        guard !set.isEmpty || !clear.isEmpty else { return nil }
        let id = UUID().uuidString, timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let payload = try JSONSerialization.data(withJSONObject: ["baseRevision": base.revision, "clientMutationId": id, namespace.hashKey: base.hash, namespace.setKey: set, namespace.clearKey: clear, "updatedAt": timestamp], options: [.sortedKeys])
        return Pending(namespace: namespace, base: base, target: target, mutationID: id, updatedAt: timestamp, payload: payload)
    }
}
