#if canImport(Network)
import Foundation
import Network

public enum LocalNetworkError: Error, Equatable, Sendable {
    /// The user does not let the app use the local network. That can be changed in the settings of the
    /// system, under Privacy & Security.
    case accessDenied
    case system(NWError)
}

/// Another device nearby that offers the service.
public struct LocalNetworkPeer: Hashable, Sendable {
    public let id: PeerID
    public let group: String
    /// What the device tells about itself. Nobody checks whether it is true.
    public let attributes: [String: String]
}

/// Connects devices that are near each other: over the network they are both in, or directly from
/// device to device with Apple's peer-to-peer Wi-Fi. That needs neither a server nor the internet.
///
/// All devices that use the same service type and the same group find each other with Bonjour. Every
/// one of them connects to every other, and again whenever a connection is lost. The peers are named by
/// their ``PeerID/rawValue``, and have to prove that it is theirs. The connections are not encrypted:
/// only the private messages of a ``Mesh`` are.
///
/// The Info.plist of the app needs the service type under `NSBonjourServices`, and a text under
/// `NSLocalNetworkUsageDescription` that the system shows when it asks the user for permission. Without
/// it, ``TransportEvent/failed(_:)`` comes with ``LocalNetworkError/accessDenied``.
public final class LocalNetworkTransport: Transport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>
    public let maximumMessageSize = 64 * 1024

    private let serviceType: String
    private let group: String
    private let identity: MeshIdentity
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let queue = DispatchQueue(label: "dandelion-mesh.local-network")

    // Everything from here on is only used on the queue
    private var attributes: [String: String]
    private var isClosed = false
    private var listener: NWListener?
    private var browser: ServiceBrowser?
    /// The others in the group, and where to reach them.
    private var endpoints: [PeerID: NWEndpoint] = [:]
    /// All connections, also those that are still being made.
    private var connections: [PeerConnection] = []
    /// The peers that are not called again for a moment.
    private var resting: Set<PeerID> = []

    /// Starts to look for the others at once.
    ///
    /// - Parameters:
    ///   - serviceType: The name of the service in Bonjour, such as `_mygame._tcp`.
    ///   - identity: The one that the ``Mesh`` will have too.
    ///   - group: Only devices that name the same group are connected, for example by the code of a room.
    ///   - attributes: What ``nearbyPeers(serviceType:)`` tells others about this device. All of it has
    ///     to fit into a few hundred bytes.
    public init(serviceType: String, identity: MeshIdentity, group: String, attributes: [String: String] = [:]) {
        self.serviceType = serviceType
        self.identity = identity
        self.group = group
        self.attributes = attributes
        (events, continuation) = AsyncStream.makeStream()
        queue.async { [weak self] in
            self?.listen()
            self?.search(true)
        }
    }

    deinit {
        listener?.cancel()
        browser?.cancel()
        for connection in connections { connection.end() }
        continuation.finish()
    }

    /// Changes what others are told about this device.
    public func setAttributes(_ attributes: [String: String]) {
        queue.async { [self] in
            guard attributes != self.attributes else { return }
            self.attributes = attributes
            listener?.service = service
        }
    }

    /// Looking for others can slow down the Wi-Fi of the device. Turn it off when everybody is there,
    /// and on again when somebody is lost.
    public func setSearching(_ isSearching: Bool) {
        queue.async { [self] in search(isSearching) }
    }

    public func send(_ data: Data, to peer: String) throws {
        queue.async { [self] in link(to: PeerID(rawValue: peer))?.send(data) }
    }

    public func close() {
        queue.async { [self] in
            guard !isClosed else { return }
            isClosed = true
            listener?.cancel()
            listener = nil
            search(false)
            for connection in connections { connection.end() }
            continuation.finish()
        }
    }

    // MARK: Being found

    private var service: NWListener.Service {
        let record = attributes.merging(
            [ServiceBrowser.idKey: identity.id.rawValue, ServiceBrowser.groupKey: group]) { $1 }
        // a name can have 63 bytes, which is one less than an ID
        return NWListener.Service(
            name: String(identity.id.rawValue.prefix(32)), type: serviceType, txtRecord: NWTXTRecord(record))
    }

    private func listen() {
        guard !isClosed, listener == nil else { return }
        guard let listener = try? NWListener(using: .nearby) else { return retry { $0.listen() } }
        self.listener = listener
        listener.service = service
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak self] state in
            // the system ends it for example when the app was suspended
            guard case .failed = state, let self else { return }
            self.listener?.cancel()
            self.listener = nil
            retry { $0.listen() }
        }
        listener.start(queue: queue)
    }

    // MARK: Finding others

    private func search(_ isSearching: Bool) {
        guard isSearching, !isClosed else {
            browser?.cancel()
            browser = nil
            return
        }
        guard browser == nil else { return }
        browser = ServiceBrowser(serviceType: serviceType, queue: queue) { [weak self] result in
            guard let self, !isClosed else { return }
            switch result {
            case .success(let found):
                endpoints = [:]
                for (peer, endpoint) in found where peer.group == group && peer.id != identity.id {
                    endpoints[peer.id] = endpoint
                }
                connect()
            case .failure(let error):
                continuation.yield(.failed(error))
            }
        }
    }

    /// The devices nearby that offer a service, whatever their group. Lets the user choose from a list,
    /// for example. Search only for as long as the list is on the screen.
    public static func nearbyPeers(serviceType: String) -> AsyncStream<Result<[LocalNetworkPeer], LocalNetworkError>> {
        AsyncStream { continuation in
            let queue = DispatchQueue(label: "dandelion-mesh.nearby")
            let browser = ServiceBrowser(serviceType: serviceType, queue: queue) { result in
                continuation.yield(result.map { found in found.keys.sorted { $0.id < $1.id } })
            }
            continuation.onTermination = { _ in browser.cancel() }
        }
    }

    // MARK: Connections

    private func link(to peer: PeerID) -> PeerConnection? { connections.first { $0.peer == peer } }

    /// Of two devices, the one with the smaller ID calls the other. So there is never more than one
    /// connection between them.
    private func connect() {
        guard !isClosed else { return }
        for (peer, endpoint) in endpoints
        where identity.id < peer && !resting.contains(peer) && !connections.contains(where: { $0.target == peer }) {
            add(PeerConnection(NWConnection(to: endpoint, using: .nearby), to: peer, handshake: handshake))
        }
    }

    private func accept(_ connection: NWConnection) {
        // more than anybody needs, but not so many that somebody could fill our memory
        guard !isClosed, connections.count < 64 else { return connection.cancel() }
        add(PeerConnection(connection, to: nil, handshake: handshake))
    }

    private var handshake: Handshake { Handshake(identity: identity, group: group) }

    private func add(_ connection: PeerConnection) {
        connections.append(connection)
        connection.start(on: queue, maximumMessageSize: maximumMessageSize) { [weak self, weak connection] event in
            guard let self, let connection else { return }
            switch event {
            case .proved(let peer): proved(connection, peer)
            case .received(let data, let peer): continuation.yield(.received(data, from: peer.rawValue))
            case .ended: ended(connection)
            }
        }
    }

    private func proved(_ connection: PeerConnection, _ peer: PeerID) {
        guard connection.target.map({ $0 == peer }) ?? (peer < identity.id) else { return connection.end() }
        // the other device has lost the old connection, or it would not have called again
        for old in connections where old !== connection && old.peer == peer { old.end() }
        connection.peer = peer
        continuation.yield(.connected(peer.rawValue))
    }

    private func ended(_ connection: PeerConnection) {
        connections.removeAll { $0 === connection }
        guard !isClosed else { return }
        if let peer = connection.peer { continuation.yield(.disconnected(peer.rawValue)) }
        if let target = connection.target {
            resting.insert(target)
            retry {
                $0.resting.remove(target)
                $0.connect()
            }
        }
    }

    private func retry(_ work: @escaping @Sendable (LocalNetworkTransport) -> Void) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let self { work(self) }
        }
    }
}

extension NWParameters {
    /// TCP that notices within seconds when the other device is gone.
    fileprivate static var nearby: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }
}

/// Keeps looking for the devices that offer a service. Only used on its queue.
private final class ServiceBrowser: @unchecked Sendable {
    typealias Found = [LocalNetworkPeer: NWEndpoint]

    static let idKey = "peer"
    static let groupKey = "group"

    private let serviceType: String
    private let queue: DispatchQueue
    private let report: @Sendable (Result<Found, LocalNetworkError>) -> Void
    private var browser: NWBrowser?
    private var isCancelled = false

    init(
        serviceType: String, queue: DispatchQueue, report: @escaping @Sendable (Result<Found, LocalNetworkError>) -> Void
    ) {
        self.serviceType = serviceType
        self.queue = queue
        self.report = report
        queue.async { [weak self] in self?.start() }
    }

    deinit { browser?.cancel() }

    func cancel() {
        queue.async { [self] in
            isCancelled = true
            browser?.cancel()
            browser = nil
        }
    }

    private func start() {
        guard !isCancelled else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !isCancelled else { return }
            report(.success(Dictionary(results.compactMap(ServiceBrowser.peer)) { $1 }))
        }
        browser.stateUpdateHandler = { [weak self] in self?.changed($0) }
        browser.start(queue: queue)
    }

    private func changed(_ state: NWBrowser.State) {
        guard !isCancelled else { return }
        switch state {
        case .waiting(let error):
            // It also waits while the system still asks the user. Do not complain before the answer.
            queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, !isCancelled, case .waiting? = browser?.state else { return }
                report(.failure(LocalNetworkError(error)))
            }
        case .failed(let error):
            browser?.cancel()
            browser = nil
            report(.failure(LocalNetworkError(error)))
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start() }
        default: break
        }
    }

    private static func peer(_ result: NWBrowser.Result) -> (LocalNetworkPeer, NWEndpoint)? {
        guard case .bonjour(let record) = result.metadata, let id = record[idKey], let group = record[groupKey] else {
            return nil
        }
        let attributes = record.dictionary.filter { $0.key != idKey && $0.key != groupKey }
        return (LocalNetworkPeer(id: PeerID(rawValue: id), group: group, attributes: attributes), result.endpoint)
    }
}

extension LocalNetworkError {
    fileprivate init(_ error: NWError) {
        // kDNSServiceErr_PolicyDenied
        if case .dns(let code) = error, code == -65570 { self = .accessDenied } else { self = .system(error) }
    }
}

/// A connection to one device. Only used on the queue it was started on.
private final class PeerConnection: @unchecked Sendable {
    enum Event {
        case proved(PeerID)
        case received(Data, from: PeerID)
        case ended
    }

    /// Whom we have called. `nil` if the other device has called us.
    let target: PeerID?
    /// Who it is, once that is proved.
    var peer: PeerID?

    private let connection: NWConnection
    private var handshake: Handshake
    private var report: (@Sendable (Event) -> Void)?
    private var maximumMessageSize = 0

    init(_ connection: NWConnection, to target: PeerID?, handshake: Handshake) {
        self.connection = connection
        self.target = target
        self.handshake = handshake
    }

    func start(on queue: DispatchQueue, maximumMessageSize: Int, _ report: @escaping @Sendable (Event) -> Void) {
        self.maximumMessageSize = maximumMessageSize
        self.report = report
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let hello = try? handshake.hello() else { return end() }
                send(hello)
                receive()
            case .failed, .cancelled: end()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            if let self, peer == nil { end() }
        }
    }

    /// Hangs up. Reports that once, whoever did it.
    func end() {
        guard let report else { return }
        self.report = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        report(.ended)
    }

    /// TCP carries a stream of bytes, so every message starts with its size.
    func send(_ data: Data) {
        let size = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
        connection.send(content: size + data, completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, _, _ in
            guard let self, report != nil else { return }
            let size = header.map { $0.reduce(0) { $0 << 8 | Int($1) } } ?? 0
            guard header?.count == 4, (1...maximumMessageSize).contains(size) else { return end() }
            connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, _ in
                guard let self, report != nil else { return }
                guard let data, data.count == size else { return end() }
                received(data)
                receive()
            }
        }
    }

    private func received(_ data: Data) {
        if let peer {
            report?(.received(data, from: peer))
            return
        }
        do {
            switch try handshake.receive(data) {
            case .reply(let reply): send(reply)
            case .done(let peer): report?(.proved(peer))
            }
        } catch {
            end()
        }
    }
}
#endif
