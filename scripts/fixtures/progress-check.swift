import Foundation
@main struct Check {
 @MainActor static func main() async throws {
  let defaults=UserDefaults(suiteName:"test.progress."+UUID().uuidString)!
  let manifest=URL(fileURLWithPath:CommandLine.arguments[1])
  let sync=ProgressSync(defaults:defaults,archiveManifestURL:manifest)
  let map=MapState(), account=AccountState()
  precondition(sync.automaticSync(for: account))
  var pointIDs:Set<String>=[],archiveIDs:Set<String>=[]
  var revisions=["progress/v1":"0","progress/v1/archive":"0"]
  var bodies:[Data]=[], fail=true
  func state(_ ns:String)->Data {
   let archive=ns.contains("archive")
   return try! JSONSerialization.data(withJSONObject:["progress":["revision":revisions[ns]!,archive ? "archiveIndexHash":"markerIndexHash":archive ? "ah":"mh",archive ? "archiveIds":"pointIds":Array(archive ? archiveIDs:pointIDs),"retainedPointIds":[]]])
  }
  OEMAPI.handler={path,method,body in
   let ns=path.contains("/archive/") ? "progress/v1/archive":"progress/v1"
   if path.hasSuffix("/manifest"){return Data("{}".utf8)}
   if path.hasSuffix("/state"){return state(ns)}
   precondition(path.hasSuffix("/sync"))
   let json=try JSONSerialization.jsonObject(with:body!) as! [String:Any]
   if ns=="progress/v1" {
    bodies.append(body!)
    pointIDs.formUnion(json["setPointIds"] as! [String]);pointIDs.subtract(json["clearPointIds"] as! [String])
    revisions[ns]="1"
    if fail{fail=false;throw URLError(.networkConnectionLost)}
   } else {
    archiveIDs.formUnion(json["setArchiveIds"] as! [String]);archiveIDs.subtract(json["clearArchiveIds"] as! [String]);revisions[ns]="1"
   }
   return try JSONSerialization.data(withJSONObject:["progress":["revision":revisions[ns]!, ns.contains("archive") ? "archiveIndexHash":"markerIndexHash":ns.contains("archive") ? "ah":"mh"]])
  }
  map.collected=["a"];map.readArchives=["doc"]
  await sync.synchronize(map:map,account:account)
  precondition(sync.error != nil && pointIDs==["a"])
  sync.setAutomaticSync(false, map: map, account: account)
  await sync.synchronize(map:map,account:account)
  precondition(sync.error==nil && bodies.count==2 && bodies[0]==bodies[1],"Lost-response retry must replay identical bytes")
  precondition(archiveIDs==["doc"] && map.collected==["a"])
  precondition(ProgressSync.choose(.cloud,local:["a","legacyLocal"],remote:["b","legacyCloud"],known:["a","b"])==["b","legacyLocal","legacyCloud"])
  precondition(ProgressSync.rebase(target:["b"],original:["a"],current:["a","late"])==["b","late"])
  let base=ProgressSync.State(revision:"r",hash:"h",ids:["a"],updatedAt:nil)
  let pending=try ProgressSync.pending(namespace:.archives,base:base,target:["b"])!
  let json=try JSONSerialization.jsonObject(with:pending.payload) as! [String:Any]
  precondition(json["archiveIndexHash"] as? String=="h" && json["markerIndexHash"]==nil)
  // Simultaneous local and remote changes require an explicit choice.
  map.collected=["a","legacyLocal"];pointIDs=["b","legacyCloud"];revisions["progress/v1"]="2"
  await sync.synchronize(map:map,account:account);precondition(sync.conflict != nil)
  await sync.resolve(.cloud,map:map,account:account)
  precondition(map.collected==["b","legacyLocal","legacyCloud"])
  // A previous account's visible local data must not overwrite an empty account.
  sync.resetSession();account.user = .init(uid:"second");account.sessionID=UUID();pointIDs=[];revisions["progress/v1"]="0"
  await sync.synchronize(map:map,account:account)
  precondition(sync.conflict != nil && pointIDs.isEmpty)
  precondition(ProgressSync.normalize([" a ", "a", "", " "])==["a"])
  let namespaceConflict=ProgressSync.Conflict(source:.cloud,local:.init(points:["same"],archives:["same"]),remote:.init(points:[],archives:[]),remoteUpdatedAt:nil)
  precondition(namespaceConflict.mergedCount==2,"Marker and archive IDs must not collapse across namespaces")
  sync.resetSession()
  let locator=LocatorState(defaults:defaults)
  try await bindingChecks(map:map,account:account,locator:locator,sync:sync)
  // An A→B→A session generation invalidates the older in-flight operation even
  // though the visible UID is equal again.
  sync.resetSession();account.user = .init(uid:"test");account.sessionID=UUID()
  var blocked:CheckedContinuation<Data,Error>?
  OEMAPI.handler={_,_,_ in try await withCheckedThrowingContinuation{blocked=$0}}
  let oldTask=Task{await sync.synchronize(map:map,account:account)}
  while blocked==nil {await Task.yield()}
  let oldContinuation=blocked!;blocked=nil
  sync.resetSession();account.sessionID=UUID()
  let newTask=Task{await sync.synchronize(map:map,account:account)}
  while blocked==nil {await Task.yield()}
  oldContinuation.resume(returning:Data("{}".utf8));await oldTask.value
  precondition(sync.busy,"Old completion cleared the newer operation")
  blocked!.resume(throwing:URLError(.notConnectedToInternet));await newTask.value
  precondition(!sync.busy && sync.error != nil)
  sync.resetSession();account.sessionID=UUID()
  let conflictDefaults=UserDefaults(suiteName:"test.progress.conflict."+UUID().uuidString)!
  let conflictSync=ProgressSync(defaults:conflictDefaults,archiveManifestURL:manifest)
  let conflictMap=MapState();conflictMap.collected=["a"]
  var advanced=false
  OEMAPI.handler={path,_,_ in
   if path.hasSuffix("/manifest"){return Data("{}".utf8)}
   if path.hasSuffix("/sync"){advanced=true;throw OEMAPI.Failure(message:"conflict",status:409)}
   let archive=path.contains("/archive/")
   return try JSONSerialization.data(withJSONObject:["progress":["revision":advanced ? "2":"0",archive ? "archiveIndexHash":"markerIndexHash":archive ? "ah":"mh",archive ? "archiveIds":"pointIds":(!archive && advanced) ? ["b"]:[],"retainedPointIds":[]]])
  }
  await conflictSync.synchronize(map:conflictMap,account:account)
  precondition(conflictSync.conflict?.remote.points==["b"],"Conflict recovery must retain the initiating identity")
  // Delay between operation startup and credential acquisition, then switch
  // identities. Production sync must bind all network calls before this delay.
  sync.resetSession();account.sessionID=UUID()
  var credentialGate:CheckedContinuation<Void,Error>?
  var sent=0
  OEMAPI.beforeCredentials={try await withCheckedThrowingContinuation{credentialGate=$0}}
  OEMAPI.handler={_,_,_ in sent += 1;return Data("{}".utf8)}
  let delayedSync=Task{await sync.synchronize(map:map,account:account)}
  while credentialGate==nil {await Task.yield()}
  sync.resetSession();account.sessionID=UUID()
  credentialGate!.resume();await delayedSync.value
  precondition(sent==0,"Old sync borrowed the new identity before sending")
  credentialGate=nil
  let delayedOfficial=Task{await sync.importOfficial(map:map,account:account,locator:locator)}
  while credentialGate==nil {await Task.yield()}
  sync.resetSession();account.sessionID=UUID()
  credentialGate!.resume();await delayedOfficial.value
  precondition(sent==0,"Old official import borrowed the new identity")
  OEMAPI.beforeCredentials=nil
  print("ProgressSync passed: exact pending replay, both namespaces, conflict choice, retained IDs, concurrent edits account ownership and A→B→A stale completion; credential-race sync/official sends rejected")
  try await automaticSyncChecks(manifest)
  try await reachabilityRecoveryCheck(manifest)
 }

 @MainActor static func automaticSyncChecks(_ manifest: URL) async throws {
  let suite = "test.progress.automatic." + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let account = AccountState()
  let map = MapState()
  let sync = ProgressSync(defaults: defaults, archiveManifestURL: manifest)
  let origin = OEMAPI.base
  defer { OEMAPI.base = origin; sync.resetSession() }
  var runs = 0
  var heldManifest: CheckedContinuation<Void, Never>?
  var hold = false
  OEMAPI.handler = { path, _, _ in
   if path == "progress/v1/manifest" {
    runs += 1
    if hold { await withCheckedContinuation { heldManifest = $0 } }
   }
   if path.hasSuffix("/manifest") { return Data("{}".utf8) }
   if path.contains("/archive/") {
    return Data(#"{"progress":{"revision":"0","archiveIndexHash":"ah","archiveIds":[]}}"#.utf8)
   }
   return Data(#"{"progress":{"revision":"0","markerIndexHash":"mh","pointIds":[]}}"#.utf8)
  }

  precondition(sync.automaticSync(for: account))
  sync.resume(map: map, account: account)
  let first = NWPathMonitor.latest!
  sync.setAutomaticSync(false, map: map, account: account)
  precondition(first.cancelled)
  precondition(!ProgressSync(defaults: defaults).automaticSync(for: account))
  OEMAPI.base = URL(string: "http://localhost:8787/path")!
  precondition(!sync.automaticSync(for: account), "A path on the same origin must share the preference")
  OEMAPI.base = URL(string: "http://localhost:8788")!
  precondition(sync.automaticSync(for: account), "A different origin must default to enabled")
  OEMAPI.base = origin
  account.user = .init(uid: "other")
  account.sessionID = UUID()
  precondition(sync.automaticSync(for: account), "A different account must default to enabled")
  account.user = .init(uid: "test")
  account.sessionID = UUID()
  precondition(!sync.automaticSync(for: account))
  first.emit(.unsatisfied)
  first.emit(.satisfied)
  sync.resume(map: map, account: account)
  sync.localDidChange(map: map, account: account)
  try await Task.sleep(for: .milliseconds(50))
  precondition(runs == 0, "Disabled sync ran a queued resume or reachability callback")

  await sync.synchronize(map: map, account: account)
  precondition(runs == 1 && sync.lastSyncedAt != nil, "Manual sync must work while disabled")
  sync.setAutomaticSync(true, map: map, account: account)
  let second = NWPathMonitor.latest!
  sync.setAutomaticSync(true, map: map, account: account)
  second.emit(.satisfied)
  try await Task.sleep(for: .milliseconds(50))
  precondition(runs == 2 && !sync.busy, "Re-enabling must resume once even if the first path is reachable")
  second.emit(.unsatisfied)
  try await Task.sleep(for: .milliseconds(20))
  second.emit(.satisfied)
  sync.setAutomaticSync(false, map: map, account: account)
  sync.setAutomaticSync(true, map: map, account: account)
  try await Task.sleep(for: .milliseconds(50))
  precondition(runs == 3, "Queued callback from the previous enablement must stay invalid")

  hold = true
  for _ in 0..<10 { sync.localDidChange(map: map, account: account) }
  for _ in 0..<100 where heldManifest == nil { try await Task.sleep(for: .milliseconds(10)) }
  guard let continuation = heldManifest else { preconditionFailure("Dirty timer did not start sync") }
  // Start another dirty timer while the current automatic operation is held.
  // Its busy-path retry must be cancelled independently of the active request.
  sync.localDidChange(map: map, account: account)
  try await Task.sleep(for: .milliseconds(100))
  sync.setAutomaticSync(false, map: map, account: account)
  precondition(sync.busy, "Disabling must allow an in-flight operation to finish")
  hold = false
  continuation.resume()
  try await Task.sleep(for: .milliseconds(2100))
  precondition(runs == 4 && !sync.busy && sync.error == nil && sync.lastSyncedAt != nil,
               "Disabling must cancel the dirty retry and allow the in-flight operation to finish")

  let third = NWPathMonitor.latest!
  sync.setAutomaticSync(true, map: map, account: account)
  try await Task.sleep(for: .milliseconds(50))
  sync.localDidChange(map: map, account: account)
  sync.setAutomaticSync(false, map: map, account: account)
  account.user = .init(uid: "other")
  account.sessionID = UUID()
  sync.resume(map: map, account: account)
  third.emit(.satisfied)
  try await Task.sleep(for: .milliseconds(2100))
  precondition(runs == 6 && sync.automaticSync(for: account), "Old-account timers must not sync the new session")
  print("PASS: automatic sync default, origin and account isolation, queued resume, stale reachability, manual sync while off, single re-enable, in-flight completion, dirty retry and account switching")
 }

 @MainActor static func reachabilityRecoveryCheck(_ manifest: URL) async throws {
  let suite = "test.progress.reachability." + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  let sync = ProgressSync(defaults: defaults, archiveManifestURL: manifest)
  defer { sync.resetSession(); defaults.removePersistentDomain(forName: suite) }
  let account = AccountState()
  let map = MapState()
  var runs = 0
  var heldRequest: CheckedContinuation<Void, Never>?
  OEMAPI.handler = { path, _, _ in
   if path == "progress/v1/manifest" {
    runs += 1
    if runs == 1 {
     await withCheckedContinuation { heldRequest = $0 }
     throw URLError(.notConnectedToInternet)
    }
   }
   if path.hasSuffix("/manifest") { return Data("{}".utf8) }
   if path.contains("/archive/") {
    return Data(#"{"progress":{"revision":"0","archiveIndexHash":"ah","archiveIds":[]}}"#.utf8)
   }
   return Data(#"{"progress":{"revision":"0","markerIndexHash":"mh","pointIds":[]}}"#.utf8)
  }

  sync.resume(map: map, account: account)
  for _ in 0..<100 where heldRequest == nil { try await Task.sleep(for: .milliseconds(5)) }
  guard let heldRequest, let monitor = NWPathMonitor.latest else {
   preconditionFailure("Initial automatic sync did not reach the held request")
  }
  monitor.emit(.unsatisfied)
  try await Task.sleep(for: .milliseconds(20))
  monitor.emit(.satisfied)
  try await Task.sleep(for: .milliseconds(20))
  precondition(sync.busy && runs == 1, "The recovery signal must arrive during the held sync")
  heldRequest.resume()
  for _ in 0..<100 where sync.lastSyncedAt == nil { try await Task.sleep(for: .milliseconds(5)) }
  precondition(runs == 2 && !sync.busy && sync.error == nil && sync.lastSyncedAt != nil,
               "Reachability recovery must retry once after the failing sync finishes")
  print("PASS: reachability recovery during an in-flight failure")
 }
}
