// Compile the production network coordinator with a recording transport. The
// transport records the TaskLocal owner; it never opens a real socket or API.
import {mkdtemp,readFile,writeFile,rm} from 'node:fs/promises';
import {execFileSync} from 'node:child_process';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const source=await readFile(path.join(root,'OEMiOS/Notifications/NotificationsState.swift'),'utf8');
const fixtures=String.raw`
enum Scope { @TaskLocal static var owner: UUID? }
@MainActor enum OEMAPI {
 static let base = URL(string:"http://127.0.0.1:1")!
 static let session = URLSession(configuration:.ephemeral)
 static var calls: [UUID?] = []
 static var afterPost: (() -> Void)?
 struct Failure: Error { let status: Int? }
 static func authenticatedRequest(url: URL) async -> URLRequest { URLRequest(url:url) }
 static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String:String]? = nil, query: [URLQueryItem] = []) async throws -> T {
  // Keep the live-start read suspended so this test has no WebSocket side effects.
  if path == "notify/v1/unread-count" { try await Task.sleep(for:.seconds(3600)); throw CancellationError() }
  calls.append(Scope.owner)
  return try JSONDecoder().decode(T.self,from:Data(#"{"items":[],"nextCursor":null,"unread":{"system":0,"community":0,"total":0}}"#.utf8))
 }
 static func post<T: Decodable,P:Encodable>(_ path:String,payload:P) async throws -> T {
  calls.append(Scope.owner); afterPost?()
  return try JSONDecoder().decode(T.self,from:Data(#"{"unread":{"system":0,"community":0,"total":0}}"#.utf8))
 }
}
@MainActor final class AccountState {
 struct User { let uid:String }
 var user: User? = User(uid:"A")
 var sessionID = UUID()
 func withSession<T>(expected:UUID,operation action:() async throws -> T) async throws -> T {
  guard expected == sessionID, user != nil else {throw CancellationError()}
  return try await Scope.$owner.withValue(expected) { try await action() }
 }
}
@main struct EpochCheck {
 @MainActor static func main() async {
  let account = AccountState(), state = NotificationsState()
  let original = account.sessionID
  await state.markRead(ids:["one"],category:"system",account:account,expected:original)
  precondition(OEMAPI.calls.count == 1 && OEMAPI.calls[0] == original,"Mutation must enter identity scope")
  OEMAPI.calls=[]
  account.sessionID=UUID()
  await state.load(category:"system",account:account,expected:original)
  await state.markRead(ids:nil,category:"system",account:account,expected:original)
  state.markVisible("old-visible",account:account,expected:original)
  precondition(OEMAPI.calls.isEmpty,"Delayed old tasks must not borrow the replacement account")
  let batchOwner=account.sessionID
  state.start(account:account)
  OEMAPI.afterPost={account.sessionID=UUID();account.user=AccountState.User(uid:"B")}
  await state.markRead(ids:(0..<201).map(String.init),category:"system",account:account,expected:batchOwner)
  precondition(OEMAPI.calls.count == 1 && OEMAPI.calls[0] == batchOwner,"Remaining batches must stop when identity changes")
  state.stop(); OEMAPI.afterPost=nil
  await Task.yield()
  print("PASS: mutation TaskLocal identity, delayed old reads/writes/visible flush, account change between batches")
 }
}
`;
const dir=await mkdtemp(path.join(tmpdir(),'oem-notify-epoch-'));
try {
 const file=path.join(dir,'Epoch.swift');await writeFile(file,source+'\n'+fixtures);
 execFileSync('swiftc',['-parse-as-library',file,'-o',path.join(dir,'check')],{stdio:'inherit'});
 execFileSync(path.join(dir,'check'),[],{stdio:'inherit'});
}finally{await rm(dir,{recursive:true,force:true});}
