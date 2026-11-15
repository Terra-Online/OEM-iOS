import Foundation
@MainActor final class MapState {
 struct Catalog {
  struct Manifest {let markerIndexHash:String;let pointIds:[String]}
  var progress:Manifest? = Manifest(markerIndexHash:"mh",pointIds:["a","b"])
 }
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
 static let base=URL(string:"http://localhost:8787")!
 struct Empty:Decodable {}
 struct Failure:Error{var status:Int}
 static var identity=UUID()
 static var beforeCredentials:(() async throws -> Void)?
 static var handler:((String,String,Data?) async throws ->Data)!
 static func request<T:Decodable>(_ path:String,method:String="GET",query:[URLQueryItem]=[],encodedBody:Data?=nil)async throws->T {
  if let beforeCredentials { try await beforeCredentials() }
  // Model the API transport seam: a request can only borrow credentials from
  // the identity bound by the originating operation, never the latest login.
  guard let expected=TransportContext.expected, expected==identity else { throw CancellationError() }
  let bytes=try await handler(path,method,encodedBody)
  guard expected==identity else { throw CancellationError() }
  return try JSONDecoder().decode(T.self,from:bytes)
 }
}
