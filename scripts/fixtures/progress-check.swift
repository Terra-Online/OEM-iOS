import Foundation
@main struct Check {
 @MainActor static func main() async throws {
  let defaults=UserDefaults(suiteName:"test.progress."+UUID().uuidString)!
  let manifest=URL(fileURLWithPath:CommandLine.arguments[1])
  let sync=ProgressSync(defaults:defaults,archiveManifestURL:manifest)
  let map=MapState(), account=AccountState()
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
  OEMAPI.handler={path,_,_ in
   precondition(path=="sync/v1/official")
   return Data(#"{"pointIds":["official"],"timestamp":"2026-11-13T00:00:00Z"}"#.utf8)
  }
  let beforeArchives=map.readArchives
  await sync.importOfficial(map:map,account:account)
  precondition(sync.conflict?.source == .official && sync.conflict?.remote.points==["official"])
  precondition(map.readArchives==beforeArchives && sync.conflict?.remote.archives==beforeArchives)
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
   if path.hasSuffix("/sync"){advanced=true;throw OEMAPI.Failure(status:409)}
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
  let delayedOfficial=Task{await sync.importOfficial(map:map,account:account)}
  while credentialGate==nil {await Task.yield()}
  sync.resetSession();account.sessionID=UUID()
  credentialGate!.resume();await delayedOfficial.value
  precondition(sent==0,"Old official import borrowed the new identity")
  OEMAPI.beforeCredentials=nil
  print("ProgressSync passed: exact pending replay, both namespaces, conflict choice, retained IDs, concurrent edits account ownership and A→B→A stale completion; credential-race sync/official sends rejected")
 }
}
