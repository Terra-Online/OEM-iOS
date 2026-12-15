import Foundation

extension Check {
    @MainActor static func bindingChecks(map: MapState, account: AccountState, locator: LocatorState, sync: ProgressSync) async throws {
        let first = #"{"bound":true,"enabled":true,"roleId":"A","serverId":1,"provider":"skland","bindingVersion":1}"#
        let second = #"{"bound":true,"enabled":true,"roleId":"B","serverId":1,"provider":"skland","bindingVersion":2}"#
        let legacy = #"{"bound":true,"enabled":true,"roleId":"A","serverId":1}"#
        let otherProvider = first.replacingOccurrences(of: "skland", with: "skport")
        let rebind = first.replacingOccurrences(of: #""bindingVersion":1"#, with: #""bindingVersion":3"#)
        let status = "binding/v1/endfield/status"
        func response(_ binding: String) -> Data { Data(#"{"binding":\#(binding)}"#.utf8) }
        func summary(_ binding: String) throws -> OEMAPI.BindingSummary {
            try JSONDecoder().decode(OEMAPI.BindingSummary.self, from: Data(binding.utf8))
        }
        let original = try summary(first)
        let old = try summary(legacy)
        let missing = try JSONDecoder().decode(LocatorState.Envelope.self, from: Data("{}".utf8))
        try missing.validate(original)
        try missing.validate(old, stream: true)
        do { try missing.validate(old); preconditionFailure("Unpinned HTTP data needs a binding") }
        catch is LocatorState.BindingChanged {}
        for different in [otherProvider, rebind, second, #"{"bound":false,"enabled":false}"#] {
            let packet = try JSONDecoder().decode(LocatorState.Envelope.self, from: response(different))
            do { try packet.validate(original, stream: true); preconditionFailure("Accepted another binding") }
            catch is LocatorState.BindingChanged {}
        }
        let query = { @MainActor in Dictionary(uniqueKeysWithValues: OEMAPI.queryItems.map { ($0.name, $0.value!) }) }
        let owner = account.user!.uid
        let data = #"{"pos":{"x":1,"y":2,"z":3},"mapId":"map01","levelId":"","isOnline":true}"#
        var reads = 0, confirmations = 0
        OEMAPI.handler = { path, _, _ in
            precondition(OEMAPI.expectedOwner == owner)
            if path == status {
                precondition(!locator.active && map.playerPosition == nil && locator.packet == nil)
                return response(second)
            }
            precondition(path == "locator/position")
            if query()["socket_ticket"] == nil {
                precondition(query() == ["binding":"1","expectedBindingVersion":"1"])
                confirmations += 1
                if confirmations == 1 {
                    throw OEMAPI.Failure(message: "opaque", status: 401, code: "ENDFIELD_POSITION_UNAVAILABLE")
                }
                return Data(#"{"data":\#(data)}"#.utf8)
            }
            reads += 1
            let version = reads == 1 ? "1" : "2"
            precondition(query() == ["expectedBindingVersion":version,"binding":"1","socket_ticket":"1"])
            if reads == 3 {
                // The text deliberately resembles a retryable code. Only the code and reason matter.
                throw OEMAPI.Failure(message: "ENDFIELD_POSITION_UNAVAILABLE", status: 401, code: "SESSION_REQUIRED")
            }
            return Data(#"{"data":\#(data),"binding":\#(reads == 1 ? first : second),"socketTicket":"token"}"#.utf8)
        }
        OEMAPI.session.connect = { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(Set(items) == [URLQueryItem(name:"ticket",value:"token"), URLQueryItem(name:"binding",value:"1")])
            precondition(locator.connected && locator.previousPacket == nil)
            if reads == 1 { locator.confirm(locator.packet!) { true } }
            return URLSessionWebSocketTask {
                if reads == 1 {
                    for _ in 0..<500 where locator.previousPacket == nil { try await Task.sleep(for: .milliseconds(10)) }
                    precondition(confirmations == 2 && locator.previousPacket != nil)
                    return .string(#"{"data":\#(data),"binding":\#(second)}"#)
                }
                precondition(locator.packet?.binding.role == "B" && locator.packet?.binding.bindingVersion == 2)
                return .string(#"{"error":{"status":401,"code":"ENDFIELD_POSITION_UNAVAILABLE","message":"temporary"}}"#)
            }
        }
        locator.start(map: map, account: account, summary: original)
        for _ in 0..<600 where locator.error != "temporary" { try await Task.sleep(for: .milliseconds(10)) }
        precondition(reads == 2 && locator.active && !locator.connected && locator.error == "temporary")
        for _ in 0..<650 where locator.active { try await Task.sleep(for: .milliseconds(10)) }
        precondition(reads == 3 && !locator.active && locator.error == "ENDFIELD_POSITION_UNAVAILABLE")
        OEMAPI.handler = { path, _, _ in
            precondition(path == "locator/position" && query() == ["binding":"1","socket_ticket":"1"])
            return Data(#"{"error":{"status":401,"code":"ENDFIELD_POSITION_UNAVAILABLE","message":"opaque","details":{"upstreamCode":"19002"}}}"#.utf8)
        }
        locator.start(map: map, account: account, summary: old)
        for _ in 0..<100 where locator.active { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!locator.active && locator.error == "locator.errors.19002")
        locator.stop(map: map)
        print("PASS: pinned locator HTTP and stream, role switch, reconnect, legacy fields, upstream reason and terminal feedback")

        let initial = map.collected, archives = map.readArchives
        var current = first, returned = first
        var requests: [String] = []
        var onRead: (() throws -> Void)?
        var timestamp = "null"
        OEMAPI.handler = { path, _, _ in
            requests.append(path)
            if path == status {
                precondition(OEMAPI.expectedOwner == owner)
                try onRead?()
                return response(current)
            }
            if path == "sync/v1/official" {
                precondition(query() == ["expectedVersion":"1"])
                return Data(#"{"binding":\#(returned),"pointIds":["a","a"],"timestamp":\#(timestamp)}"#.utf8)
            }
            precondition(map.collected.contains("a"))
            if path.hasSuffix("/manifest") { return Data("{}".utf8) }
            precondition(path.hasSuffix("/state"))
            if path.contains("/archive/") {
                return try JSONSerialization.data(withJSONObject:["progress":["revision":"0","archiveIndexHash":"ah","archiveIds":Array(archives)]])
            }
            return try JSONSerialization.data(withJSONObject:["progress":["revision":"0","markerIndexHash":"mh","pointIds":Array(map.collected)]])
        }
        func load() async {
            requests = []
            await sync.importOfficial(map: map, account: account, locator: locator)
        }
        let disabled = first.replacingOccurrences(of: #""enabled":true"#, with: #""enabled":false"#)
        for invalid in [legacy, #"{"bound":false,"enabled":false}"#, disabled] {
            current = invalid
            await load()
            precondition(requests == [status] && sync.conflict == nil && sync.error != nil)
        }
        current = first
        for invalid in [second, otherProvider, rebind, "null"] {
            returned = invalid
            await load()
            precondition(requests == [status,"sync/v1/official"] && sync.conflict == nil && sync.error != nil)
        }
        returned = first
        onRead = { if requests.count == 3 { current = second } }
        await load()
        precondition(sync.conflict == nil && sync.error != nil)
        onRead = nil
        current = first
        await load()
        precondition(requests == [status,"sync/v1/official",status] && sync.conflict?.remote.points == ["a"])
        precondition(sync.conflict?.remote.archives == archives && sync.conflict?.remoteUpdatedAt == nil)
        current = rebind
        await sync.resolve(.cloud, map: map, account: account)
        precondition(requests.count == 4 && sync.conflict == nil && map.collected == initial && sync.error != nil)
        current = first
        await load()
        locator.updateBinding(try summary(second), map: map, account: account)
        locator.updateBinding(original, map: map, account: account)
        await sync.resolve(.merge, map: map, account: account)
        precondition(requests.count == 3 && sync.conflict == nil && map.collected == initial)
        await load()
        onRead = { account.sessionID = UUID(); sync.resetSession() }
        await sync.resolve(.cloud, map: map, account: account)
        precondition(sync.conflict == nil && !sync.busy && map.collected == initial)
        onRead = nil
        timestamp = #""2026-11-13T00:00:00.100Z""#
        await load()
        precondition(sync.conflict?.remoteUpdatedAt != nil)
        await sync.resolve(.cloud, map: map, account: account)
        precondition(sync.conflict == nil && sync.error == nil && sync.lastSyncedAt != nil)
        precondition(requests[3...4] == [status,"progress/v1/manifest"])
        precondition(map.collected == initial.subtracting(["b"]).union(["a"]) && map.readArchives == archives)
        print("PASS: official version, stale preview and confirmation, local A → B → A, session replacement and valid import")
    }
}
