import Foundation
@MainActor final class MapState {
 struct Catalog {
  struct Manifest {let markerIndexHash:String;let pointIds:[String]}
  var progress:Manifest? = Manifest(markerIndexHash:"mh",pointIds:["a","b"])
  struct Region { let subregions:[String]? }
  struct Point { let id,type:String; let subregion:String?; let x,y:Double }
  var regions:[String:Region]=[:]
  var points:[String:[Point]]=[:]
 }
 struct CameraTarget { let x,y:Double; let region:String }
 var playerPosition:CameraTarget?
 var locatorDetached=false, locatorNearbyIDs=Set<String>()
 var region="Valley_4"
 func focus(x:Double,y:Double,region:String){}
 func isCollected(_ point: Catalog.Point)->Bool { collected.contains(point.id) }
 let catalog=Catalog()
 var collected:Set<String>=[]
 var readArchives:Set<String>=[]
 var progressOwner:String?
 var archiveProgressOwner:String?
 func replaceCollected(_ ids:Set<String>){collected=ids}
 func replaceReadArchives(_ ids:Set<String>){readArchives=ids}
 func ui(_ key:String,_ values:[String:String]=[:])->String{key}
}
@MainActor final class AccountState {
 struct User {let uid:String;var needsProfileSetup=false}
 var user:User?=User(uid:"test")
 var sessionID=UUID() { didSet { OEMAPI.identity = sessionID } }
 init() { OEMAPI.identity = sessionID }
 func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
  guard sessionID == expected else { throw CancellationError() }
  return try await TransportContext.$expected.withValue(expected) { try await operation() }
 }
}
enum TransportContext {
 @TaskLocal static var expected: UUID?
}
@MainActor enum OEMAPI {
 static var base=URL(string:"http://localhost:8787")!
 struct Empty:Decodable {}
 static let session=SocketSession()
 static func authenticatedRequest(url:URL) async throws -> URLRequest {
  precondition(TransportContext.expected==identity)
  return URLRequest(url:url)
 }
 static var queryItems:[URLQueryItem]=[]
 static var expectedOwner:String?
 static var identity=UUID()
 static var beforeCredentials:(() async throws -> Void)?
 static var handler:((String,String,Data?) async throws ->Data)!
 static func request<T:Decodable>(_ path:String,method:String="GET",query:[URLQueryItem]=[],encodedBody:Data?=nil,expectedUid:String?=nil)async throws->T {
  if let beforeCredentials { try await beforeCredentials() }
  // Model the API transport seam: a request can only borrow credentials from
  // the identity bound by the originating operation, never the latest login.
  guard let expected=TransportContext.expected, expected==identity else { throw CancellationError() }
  queryItems=query
  expectedOwner=expectedUid
  let bytes=try await handler(path,method,encodedBody)
  guard expected==identity else { throw CancellationError() }
  return try JSONDecoder().decode(T.self,from:bytes)
 }
}

@MainActor final class SocketSession {
 var connect: ((URLRequest) -> URLSessionWebSocketTask)!
 func webSocketTask(with request:URLRequest) -> URLSessionWebSocketTask { connect(request) }
}

@MainActor final class URLSessionWebSocketTask {
 typealias Message = Foundation.URLSessionWebSocketTask.Message
 let receive: () async throws -> Message
 init(_ receive: @escaping () async throws -> Message) { self.receive=receive }
 func resume() {}
 func cancel(with: Foundation.URLSessionWebSocketTask.CloseCode, reason: Data?) {}
}

struct NWPath {
 enum Status { case satisfied, unsatisfied }
 let status: Status
}

final class NWPathMonitor {
 static var latest: NWPathMonitor?
 var pathUpdateHandler: ((NWPath) -> Void)?
 private(set) var cancelled = false

 func start(queue: DispatchQueue) { Self.latest = self }
 func cancel() { cancelled = true }
 func emit(_ status: NWPath.Status) { pathUpdateHandler?(NWPath(status: status)) }
}
