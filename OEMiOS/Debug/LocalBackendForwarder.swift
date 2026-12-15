#if DEBUG && !targetEnvironment(simulator)
import CryptoKit
import Foundation
import Network
import Security

// The listener and all relay state are confined to one serial queue.
final class LocalBackendForwarder: @unchecked Sendable {
    static let port: NWEndpoint.Port = 8787
    private static let maxConnections = 32

    private let queue = DispatchQueue(label: "org.opendfieldmap.local-backend")
    private let upstream: NWEndpoint
    private let certificateSHA256: String?
    private var listeners: [NWListener] = []
    private var readyListeners: Set<ObjectIdentifier> = []
    private var startupWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var relays: [UUID: Relay] = [:]

    private init(upstream: NWEndpoint, certificateSHA256: String?) {
        self.upstream = upstream
        self.certificateSHA256 = certificateSHA256
    }

    static func configured() throws -> LocalBackendForwarder? {
        guard let address = OEMAPI.debugSetting("OEM_LOCAL_BACKEND_UPSTREAM_URL", plist: "OEMLocalBackendUpstreamURL") else { return nil }
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host(percentEncoded: false)?.lowercased(),
              !host.isEmpty, host != "localhost", host != "localhost.",
              IPv4Address(host)?.rawValue.first != 127, IPv6Address(host) != .loopback,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              let portNumber = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)), portNumber != 0,
              let port = NWEndpoint.Port(rawValue: portNumber) else { throw URLError(.badURL) }

        var certificateSHA256: String?
        if scheme == "https" {
            guard let digest = OEMAPI.debugSetting("OEM_LOCAL_BACKEND_CERTIFICATE_SHA256", plist: "OEMLocalBackendCertificateSHA256")?.lowercased(),
                  digest.utf8.count == 64, digest.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }) else {
                throw URLError(.serverCertificateUntrusted)
            }
            certificateSHA256 = digest
        }
        return LocalBackendForwarder(upstream: .hostPort(host: NWEndpoint.Host(host), port: port),
                                     certificateSHA256: certificateSHA256)
    }

    func prepare() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                queue.sync {
                    if Task.isCancelled { waiter.resume(throwing: CancellationError()); return }
                    if readyListeners.count == 2 { waiter.resume(); return }
                    startupWaiters[id] = waiter
                    if listeners.isEmpty { startListeners() }
                }
            }
        } onCancel: {
            self.queue.async { self.startupWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
        try Task.checkCancellation()
    }

    private func startListeners() {
        do {
            listeners = try [.ipv4(.loopback), .ipv6(.loopback)].map { (host: NWEndpoint.Host) in
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: host, port: Self.port)
                parameters.requiredInterfaceType = .loopback
                // Network.framework otherwise collides when both address families use this port.
                parameters.allowLocalEndpointReuse = true
                return try NWListener(using: parameters)
            }
        } catch {
            stopListeners(with: URLError(.cannotConnectToHost))
            return
        }

        for listener in listeners {
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listeners.contains(where: { $0 === listener }) else { return }
                switch state {
                case .ready:
                    self.readyListeners.insert(ObjectIdentifier(listener))
                    if self.readyListeners.count == 2 { self.finishStartup(.success(())) }
                case .waiting where self.readyListeners.contains(ObjectIdentifier(listener)):
                    self.stopListeners(with: URLError(.cannotConnectToHost))
                case .failed, .cancelled:
                    self.stopListeners(with: URLError(.cannotConnectToHost))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.start(queue: queue)
        }

        queue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self, weak first = listeners.first] in
            guard let self, let first, self.listeners.first === first, self.readyListeners.count != 2 else { return }
            self.stopListeners(with: URLError(.timedOut))
        }
    }

    private func finishStartup(_ result: Result<Void, Error>) {
        let waiters = startupWaiters
        startupWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func stopListeners(with error: URLError) {
        let stopped = listeners
        listeners.removeAll()
        readyListeners.removeAll()
        for listener in stopped { listener.cancel() }
        finishStartup(.failure(error))
    }

    private func accept(_ connection: NWConnection) {
        guard relays.count < Self.maxConnections else { connection.cancel(); return }
        let id = UUID()
        let remote = NWConnection(to: upstream, using: upstreamParameters())
        let relay = Relay(client: connection, upstream: remote, queue: queue) { [weak self] in self?.relays[id] = nil }
        relays[id] = relay
        relay.start()
    }

    private func upstreamParameters() -> NWParameters {
        let parameters: NWParameters
        if let certificateSHA256 {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                    complete(false)
                    return
                }
                let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                    .map { String(format: "%02x", $0) }.joined()
                // The configured DER fingerprint authenticates the development Mac's certificate.
                complete(digest == certificateSHA256)
            }, queue)
            parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }
        // An upstream hostname must never send the relay back into its own listener.
        parameters.prohibitedInterfaceTypes = [.loopback]
        return parameters
    }
}

private final class Relay: @unchecked Sendable {
    private let client: NWConnection
    private let upstream: NWConnection
    private let queue: DispatchQueue
    private let didFinish: () -> Void
    private var forwarding = false
    private var finished = false
    private var drainTimer: DispatchSourceTimer?

    init(client: NWConnection, upstream: NWConnection, queue: DispatchQueue, didFinish: @escaping () -> Void) {
        self.client = client
        self.upstream = upstream
        self.queue = queue
        self.didFinish = didFinish
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            guard let self, !self.forwarding else { return }
            switch state {
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        upstream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready where !self.forwarding && !self.finished:
                self.forwarding = true
                self.pump(from: self.client, to: self.upstream)
                self.pump(from: self.upstream, to: self.client)
            case .failed, .cancelled, .waiting(.tls):
                // Once streaming, receive/send callbacks own teardown. A failure state
                // can arrive while Network.framework still has unread bytes and EOF queued.
                if !self.forwarding { self.finish() }
            default: break
            }
        }
        client.start(queue: queue)
        upstream.start(queue: queue)
        queue.asyncAfter(deadline: .now() + .seconds(15)) { [weak self] in
            if let self, !self.forwarding { self.finish() }
        }
    }

    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, eof, error in
            guard let self, !self.finished else { return }
            guard error == nil else { self.finish(); return }
            guard eof || data?.isEmpty == false else {
                self.pump(from: source, to: destination)
                return
            }
            destination.send(content: data, contentContext: eof ? .finalMessage : .defaultMessage,
                             isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self, !self.finished else { return }
                guard error == nil else { self.finish(); return }
                if eof {
                    if self.drainTimer != nil { self.finish(); return }
                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.setEventHandler { [weak self] in self?.finish() }
                    self.drainTimer = timer
                    timer.activate()
                }
                // Only idle half-closed connections expire. A response may still be streaming.
                self.drainTimer?.schedule(deadline: .now() + .seconds(30))
                if !eof { self.pump(from: source, to: destination) }
            })
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        drainTimer?.cancel()
        client.cancel()
        upstream.cancel()
        didFinish()
    }
}
#endif
