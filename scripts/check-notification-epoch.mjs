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
 static var unreadStatus: Int?
 static var upgrades = 0
 static var beforeRejection: (() -> Void)?
 static func authenticatedRequest(url: URL) async throws -> URLRequest {
  upgrades += 1
  let response = HTTPURLResponse(url:url,statusCode:403,httpVersion:nil,headerFields:nil)!
  throw NSError(domain:NSURLErrorDomain,code:NSURLErrorBadServerResponse,userInfo:["NSHTTPURLResponse":response])
 }
 static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String:String]? = nil, query: [URLQueryItem] = []) async throws -> T {
  // Keep the live-start read suspended so this test has no WebSocket side effects.
  if path == "notify/v1/unread-count" {
   guard let unreadStatus else { try await Task.sleep(for:.seconds(3600)); throw CancellationError() }
   if unreadStatus != 200 { beforeRejection?(); throw Failure(status:unreadStatus) }
  }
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
 var challenges: [UUID] = []
 func revalidateSession(unauthorized:UUID) async { challenges.append(unauthorized) }
 func withSession<T>(expected:UUID,operation action:() async throws -> T) async throws -> T {
  guard expected == sessionID, user != nil else {throw CancellationError()}
  return try await Scope.$owner.withValue(expected) { try await action() }
 }
}
extension NotificationsState {
 func waitForRejection() async { await live?.value }
 static func checkUpgradeStatus() {
  for code in [101,401,403,429,503] {
   let response = HTTPURLResponse(url:OEMAPI.base,statusCode:code,httpVersion:nil,headerFields:nil)!
   precondition(unauthorized(URLError(.badServerResponse),response:response) == [401,403].contains(code))
  }
  precondition(!unauthorized(URLError(.notConnectedToInternet)))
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
  NotificationsState.checkUpgradeStatus()
  let owner = account.sessionID
  for code in [401,403,200] {
   OEMAPI.unreadStatus = code
   state.start(account:account)
   await state.waitForRejection()
   precondition(OEMAPI.upgrades == (code == 200 ? 1 : 0))
  }
  precondition(account.challenges == [owner,owner,owner])
  OEMAPI.unreadStatus = 401
  OEMAPI.beforeRejection = { account.sessionID = UUID() }
  state.start(account:account)
  await state.waitForRejection()
  precondition(account.challenges.count == 3 && OEMAPI.upgrades == 1)
  print("PASS: unread denial skips upgrade, handshake denial stops reconnecting, stale denial ignored")
 }
}
`;
const dir=await mkdtemp(path.join(tmpdir(),'oem-notify-epoch-'));
try {
 const file=path.join(dir,'Epoch.swift');await writeFile(file,source+'\n'+fixtures);
 execFileSync('swiftc',['-parse-as-library',file,'-o',path.join(dir,'check')],{stdio:'inherit'});
 execFileSync(path.join(dir,'check'),[],{stdio:'inherit',timeout:10000});
}finally{await rm(dir,{recursive:true,force:true});}
