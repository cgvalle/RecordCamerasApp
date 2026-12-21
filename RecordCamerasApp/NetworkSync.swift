import AppKit
import Combine
import Foundation
import Network

// Starts and stops recording on several computers at once. Same protocol as the Python app
// (recordcameras/sync.py and file_copy.py), so Macs, Windows and Linux PCs can be mixed.
// Everything here runs on the main queue, except copying files (FileCopy.swift).

enum SyncProtocol {
    static var discoveryPort: UInt16 = 47820  // UDP: server beacons
    static var controlPort: UInt16 = 47821    // TCP: server ← clients
    static var copyPort: UInt16 = 47822       // TCP: server ← clients' files
    static let magic = "recordcameras-sync"
    static let version = 1
    static let beaconInterval: TimeInterval = 1
    static let pingInterval: TimeInterval = 2
    static let timeout: TimeInterval = 7  // a peer silent this long is considered gone

    static let hostName: String = {
        let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return name.isEmpty ? "Mac" : name
    }()

    /// Plain IP text of a connection's other end: no interface suffix, no IPv4-in-IPv6 prefix.
    static func address(of endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _)? = endpoint else { return "" }
        var text: String
        switch host {
        case .ipv4(let ip): text = "\(ip)"
        case .ipv6(let ip): text = ip.asIPv4.map { "\($0)" } ?? "\(ip)"
        case .name(let name, _): text = name
        @unknown default: text = "\(host)"
        }
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
        return text
    }

    static func encode(_ message: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    static func tcp() -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = 10
        options.noDelay = true  // start and stop must leave at once
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }
}

// MARK: - Settings and state for the UI

final class NetworkSync: ObservableObject {
    enum Mode: String { case off, server, client }

    let manager: CameraManager
    @Published private(set) var mode: Mode = .off
    private(set) var host = ""
    private(set) var copyFiles = false
    private(set) var server: SyncServer?
    private(set) var client: SyncClient?
    /// Keeps macOS from napping the app, which would delay a remote start.
    private var activity: NSObjectProtocol?

    init(manager: CameraManager) {
        self.manager = manager
        let defaults = UserDefaults.standard
        apply(mode: Mode(rawValue: defaults.string(forKey: "sync.mode") ?? "") ?? .off,
              host: defaults.string(forKey: "sync.host") ?? "",
              copyFiles: defaults.bool(forKey: "sync.copy"))
    }

    func apply(mode: Mode, host: String, copyFiles: Bool) {
        let pending = client?.sender.pending ?? []
        close()
        self.host = host.trimmingCharacters(in: .whitespaces)
        self.copyFiles = copyFiles
        let changed: () -> Void = { [weak self] in self?.objectWillChange.send() }
        switch mode {
        case .off: break
        case .server: server = SyncServer(manager: manager, copyFiles: copyFiles, onChange: changed)
        case .client: client = SyncClient(manager: manager, host: self.host, pending: pending, onChange: changed)
        }
        if mode != .off {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
                                                             reason: "Synced recording")
        }
        self.mode = mode
        let defaults = UserDefaults.standard
        defaults.set(mode.rawValue, forKey: "sync.mode")
        defaults.set(self.host, forKey: "sync.host")
        defaults.set(copyFiles, forKey: "sync.copy")
    }

    func close() {
        server?.close(); server = nil
        client?.close(); client = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    var summary: String { server?.summary ?? client?.summary ?? "Sync off" }
    var details: String {
        server?.details ?? client?.details ?? "Start and stop recording on several computers at once"
    }
    /// A server with no cameras of its own can still start its clients.
    var hasClients: Bool { !(server?.clients.isEmpty ?? true) }
    var filesToCopy: Int { server?.copying ?? client?.sender.pending.count ?? 0 }
    var failed: Bool { server?.error != nil }
}

// MARK: - A TCP connection carrying one JSON message per line

final class MessageConnection {
    let connection: NWConnection
    var onReady: () -> Void = {}
    var onMessage: ([String: Any]) -> Void = { _ in }
    /// Called once, when the connection fails or either side closes it.
    var onClose: () -> Void = {}
    private(set) var isReady = false
    private var isClosed = false
    private var buffer = Data()

    init(_ connection: NWConnection) { self.connection = connection }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.onReady()
                self.receive()
            case .waiting, .failed, .cancelled: self.close()  // waiting: unreachable; the caller retries
            default: break
            }
        }
        connection.start(queue: .main)
    }

    func send(_ message: [String: Any]) {
        connection.send(content: SyncProtocol.encode(message), completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            self.buffer.append(data ?? Data())
            while let end = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer[self.buffer.startIndex..<end]
                self.buffer = Data(self.buffer[(end + 1)...])
                if let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    self.onMessage(message)
                }
                if self.isClosed { return }
            }
            if isComplete || error != nil || self.buffer.count > 1 << 20 { self.close() } else { self.receive() }
        }
    }

    /// Closes after sending what is already queued.
    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection] _ in connection.cancel() })
        isReady = false
        isClosed = true
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        isReady = false
        connection.cancel()
        onClose()
    }
}

// MARK: - Server

final class SyncServer {
    final class Client {
        let link: MessageConnection
        let address: String
        var name = ""
        var recording = false
        var cameras = 0
        var copying = 0
        var error: String?
        var lastSeen = Date()
        var label: String { name.isEmpty ? address : name }

        init(link: MessageConnection) {
            self.link = link
            address = SyncProtocol.address(of: link.connection.endpoint)
        }
    }

    private(set) var clients: [Client] = []
    private(set) var error: String?
    private let manager: CameraManager
    private let onChange: () -> Void
    private var listener: NWListener?
    private var receiver: FileReceiver?
    private var beacon: Beacon?
    private var timers: [Timer] = []
    private var subscriptions: Set<AnyCancellable> = []
    /// Where each session is saved: the output folder may be changed before the files arrive.
    private var sessionDirs: [String: URL] = [:]

    init(manager: CameraManager, copyFiles: Bool, onChange: @escaping () -> Void) {
        self.manager = manager
        self.onChange = onChange
        if copyFiles {
            receiver = FileReceiver(
                sessionFolder: { [weak self] session in
                    self?.sessionDirs[session] ?? manager.outputDir.appendingPathComponent(session)
                },
                onReceived: { [weak self] url in
                    manager.lastSessionDir = url.deletingLastPathComponent().deletingLastPathComponent()
                    self?.onChange()
                },
                onError: { [weak self] in self?.fail($0) })
        }
        listen()

        beacon = Beacon()
        beacon?.send()
        timers = [
            .scheduledTimer(withTimeInterval: SyncProtocol.beaconInterval, repeats: true) { [weak self] _ in
                guard let self, self.error == nil else { return }
                self.beacon?.send()
            },
            .scheduledTimer(withTimeInterval: SyncProtocol.pingInterval, repeats: true) { [weak self] _ in
                self?.ping()
            },
        ]
        timers.forEach { RunLoop.main.add($0, forMode: .common) }

        manager.recordingStarted.sink { [weak self] dir in
            self?.sessionDirs[dir.lastPathComponent] = dir
            self?.broadcast(["type": "start", "session": dir.lastPathComponent])
        }.store(in: &subscriptions)
        manager.recordingStopped.sink { [weak self] in
            self?.broadcast(["type": "stop"])
        }.store(in: &subscriptions)
    }

    private func listen() {
        do {
            let listener = try NWListener(using: SyncProtocol.tcp(),
                                          on: NWEndpoint.Port(rawValue: SyncProtocol.controlPort)!)
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    self?.fail("Can't listen on port \(SyncProtocol.controlPort): \(error.localizedDescription)")
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            fail("Can't listen on port \(SyncProtocol.controlPort): \(error.localizedDescription)")
        }
    }

    private func fail(_ message: String) {
        error = message
        onChange()
    }

    private func accept(_ connection: NWConnection) {
        let link = MessageConnection(connection)
        let client = Client(link: link)
        link.onReady = { [weak self, weak link] in
            guard let self, let link else { return }
            self.clients.append(client)
            self.updatePeers()
            link.send(["type": "hello", "name": SyncProtocol.hostName, "protocol": SyncProtocol.version,
                       "copy_port": self.receiver == nil ? 0 : Int(SyncProtocol.copyPort)])
            self.onChange()
        }
        link.onMessage = { [weak self, weak client] message in
            guard let client else { return }
            client.lastSeen = Date()
            guard message["type"] as? String == "status" else { return }
            client.name = message["name"] as? String ?? ""
            client.recording = message["recording"] as? Bool ?? false
            client.cameras = message["cameras"] as? Int ?? 0
            client.copying = message["copying"] as? Int ?? 0
            client.error = message["error"] as? String
            self?.onChange()
        }
        link.onClose = { [weak self, weak client] in
            guard let self, let client else { return }
            self.clients.removeAll { $0 === client }
            self.updatePeers()
            self.onChange()
        }
        // `client` keeps `link` alive once it's in `clients`; until then the handler does.
        pendingLinks[ObjectIdentifier(link)] = link
        let ready = link.onReady, closed = link.onClose, key = ObjectIdentifier(link)
        link.onReady = { [weak self] in ready(); self?.pendingLinks[key] = nil }
        link.onClose = { [weak self] in closed(); self?.pendingLinks[key] = nil }
        link.start()
    }
    private var pendingLinks: [ObjectIdentifier: MessageConnection] = [:]

    private func updatePeers() { receiver?.setPeers(Set(clients.map(\.address))) }

    private func ping() {
        for client in clients {
            if Date().timeIntervalSince(client.lastSeen) > SyncProtocol.timeout {
                client.link.close()
            } else {
                client.link.send(["type": "ping"])
            }
        }
    }

    private func broadcast(_ message: [String: Any]) { clients.forEach { $0.link.send(message) } }

    /// Files the clients still have to send.
    var copying: Int { clients.reduce(0) { $0 + $1.copying } }

    var summary: String {
        if error != nil { return "Server · error" }
        let text = "Server · \(clients.count) client\(clients.count == 1 ? "" : "s")"
        return copying > 0 ? "\(text) · copying \(copying)" : text
    }

    var details: String {
        if let error { return error }
        if clients.isEmpty { return "Waiting for clients…" }
        return clients.sorted { $0.label < $1.label }.map { c in
            let state = c.recording ? "recording" : c.cameras > 0 ? "ready" : "no cameras selected"
            var line = "\(c.label) (\(c.address)): \(c.cameras) camera\(c.cameras == 1 ? "" : "s"), \(state)"
            if c.copying > 0 { line += ", \(c.copying) file\(c.copying == 1 ? "" : "s") to copy" }
            if let error = c.error { line += " ⚠ \(error)" }
            return line
        }.joined(separator: "\n")
    }

    func close() {
        subscriptions.removeAll()
        timers.forEach { $0.invalidate() }
        listener?.newConnectionHandler = nil
        listener?.cancel()
        receiver?.close()
        clients.forEach { $0.link.finish() }
        clients.removeAll()
        beacon = nil
    }
}

// MARK: - Client

final class SyncClient {
    let sender: FileSender
    private let manager: CameraManager
    private let host: String  // empty: find the server automatically
    private let onChange: () -> Void
    private var link: MessageConnection?
    private var beacons: BeaconListener?
    private var timer: Timer?
    private var subscriptions: Set<AnyCancellable> = []
    private var serverName: String?
    private var serverAddress = ""
    private var lastError: String?
    private var lastStatus: NSDictionary?
    private var lastHeard = Date()
    /// Where the server wants files, 0 if it doesn't.
    private var copyPort = 0
    /// Sessions started by the server, so their files are copied.
    private var sessions: Set<String> = []

    init(manager: CameraManager, host: String, pending: [PendingFile], onChange: @escaping () -> Void) {
        self.manager = manager
        self.host = host
        self.onChange = onChange
        sender = FileSender(clientName: SyncProtocol.hostName, pending: pending)
        sender.onChange = { [weak self] in
            self?.sendStatus()
            onChange()
        }
        sender.isPaused = { [weak manager] in manager?.isRecording ?? false }

        if host.isEmpty {
            beacons = BeaconListener { [weak self] address, name, port in
                guard let self, self.link == nil else { return }
                self.serverName = name
                self.connect(to: address, port: port)
            }
        } else {
            connect(to: host, port: SyncProtocol.controlPort)
        }
        let timer = Timer(timeInterval: SyncProtocol.pingInterval, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // @Published fires before the value changes; the hop to the main queue lets it settle.
        manager.$selectedIDs.map { _ in }.merge(with: manager.$isRecording.map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.sendStatus() }.store(in: &subscriptions)
        manager.$recordingError.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self] message in
            self?.lastError = message.components(separatedBy: "\n").first
            self?.sendStatus()
        }.store(in: &subscriptions)
        manager.fileReady.sink { [weak self] url in
            let session = url.deletingLastPathComponent().lastPathComponent
            guard let self, self.copyPort > 0, self.sessions.contains(session) else { return }
            self.sender.add(PendingFile(url: url, session: session))
        }.store(in: &subscriptions)
    }

    private var isConnected: Bool { link?.isReady ?? false }

    private func connect(to host: String, port: UInt16) {
        guard let port = NWEndpoint.Port(rawValue: port) else { return }
        serverAddress = host
        let link = MessageConnection(NWConnection(host: NWEndpoint.Host(host), port: port, using: SyncProtocol.tcp()))
        link.onReady = { [weak self] in
            guard let self else { return }
            self.lastHeard = Date()
            self.lastStatus = nil
            self.sendStatus()
            self.onChange()
        }
        link.onMessage = { [weak self] in self?.handle($0) }
        link.onClose = { [weak self] in
            guard let self else { return }
            self.link = nil
            self.sender.setTarget(nil)
            self.onChange()
        }
        self.link = link
        link.start()
    }

    private func handle(_ message: [String: Any]) {
        lastHeard = Date()
        switch message["type"] as? String {
        case "hello":
            serverName = message["name"] as? String ?? serverName
            copyPort = message["copy_port"] as? Int ?? 0
            if let port = UInt16(exactly: copyPort), port > 0, let link {
                let address = SyncProtocol.address(of: link.connection.currentPath?.remoteEndpoint)
                sender.setTarget(.init(host: address.isEmpty ? serverAddress : address, port: port))
            } else {
                sender.setTarget(nil)
            }
            onChange()
        case "start":
            lastError = nil
            if !manager.isRecording {
                let session = message["session"] as? String ?? ""
                if manager.selectedIDs.isEmpty {
                    lastError = "no cameras selected"
                } else if FileCopy.isSafeName(session) {
                    sessions.insert(session)
                    manager.startRecording(session: session)
                }
            }
            sendStatus(force: true)
        case "stop":
            if manager.isRecording { manager.stopRecording() }
            sendStatus(force: true)
        case "ping":
            sendStatus(force: true)
        default: break
        }
    }

    private func sendStatus(force: Bool = false) {
        guard isConnected else { return }
        let status: [String: Any] = [
            "type": "status", "name": SyncProtocol.hostName, "recording": manager.isRecording,
            "cameras": manager.selectedIDs.count, "copying": sender.pending.count,
            "error": lastError ?? sender.error ?? NSNull(),
        ]
        guard force || lastStatus != status as NSDictionary else { return }
        lastStatus = status as NSDictionary
        link?.send(status)
    }

    /// Drops a silent server (e.g. switched off) and retries a manual address.
    private func check() {
        if isConnected {
            if Date().timeIntervalSince(lastHeard) > SyncProtocol.timeout { link?.close() }
        } else if link == nil, !host.isEmpty {
            connect(to: host, port: SyncProtocol.controlPort)
        }
    }

    var summary: String {
        guard isConnected else { return host.isEmpty ? "Client · searching…" : "Client · connecting…" }
        let text = "Client · \(serverName ?? serverAddress)"
        let n = sender.pending.count
        return n > 0 ? "\(text) · copying \(n) (\(Int(sender.progress * 100))%)" : text
    }

    var details: String {
        if isConnected {
            var text = "Connected to \(serverName ?? "") (\(serverAddress)).\nRecording starts and stops with the server."
            if copyPort > 0 { text += "\nRecordings are then copied to the server." }
            if let error = sender.error { text += "\n⚠ Not copied yet: \(error)" }
            return text
        }
        if !host.isEmpty { return "Trying to reach \(host):\(SyncProtocol.controlPort)…" }
        return beacons?.error ?? "Looking for a server on the local network…"
    }

    func close() {
        subscriptions.removeAll()
        timer?.invalidate()
        beacons = nil
        sender.close()
        link?.onClose = {}
        link?.close()
        link = nil
    }
}

// MARK: - Discovery

/// Announces the server with a UDP broadcast on every network.
private final class Beacon {
    private let fd: Int32
    private let message: Data

    init() {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        message = SyncProtocol.encode(["magic": SyncProtocol.magic, "protocol": SyncProtocol.version,
                                       "name": SyncProtocol.hostName, "port": Int(SyncProtocol.controlPort)])
    }

    deinit { Darwin.close(fd) }

    func send() {
        // Each interface's own broadcast address, since 255.255.255.255 only leaves through one.
        var targets: Set<in_addr_t> = [INADDR_BROADCAST]
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
                guard let i = entry?.pointee, let address = i.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                      i.ifa_flags & UInt32(IFF_UP) != 0, i.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                      i.ifa_flags & UInt32(IFF_BROADCAST) != 0, let broadcast = i.ifa_dstaddr else { continue }
                targets.insert(broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            }
        }
        for target in targets {
            var address = ipv4Address(target, port: SyncProtocol.discoveryPort)
            message.withUnsafeBytes { bytes in
                _ = withSocketAddress(&address) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, $1) }
            }
        }
    }
}

/// Hears the server's beacons.
private final class BeaconListener {
    private(set) var error: String?
    private var source: DispatchSourceRead?

    init(onServer: @escaping (_ address: String, _ name: String?, _ port: UInt16) -> Void) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var local = ipv4Address(INADDR_ANY, port: SyncProtocol.discoveryPort)
        guard withSocketAddress(&local, { bind(fd, $0, $1) }) == 0 else {
            error = "Can't listen on port \(SyncProtocol.discoveryPort): \(String(cString: strerror(errno))). "
                + "Enter the server's address instead."
            Darwin.close(fd)
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                var from = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
                }
                guard n > 0 else { return }
                guard let beacon = (try? JSONSerialization.jsonObject(with: Data(buffer[..<n]))) as? [String: Any],
                      beacon["magic"] as? String == SyncProtocol.magic,
                      beacon["protocol"] as? Int == SyncProtocol.version else { continue }
                let port = (beacon["port"] as? Int).flatMap(UInt16.init(exactly:)) ?? SyncProtocol.controlPort
                onServer(String(cString: inet_ntoa(from.sin_addr)), beacon["name"] as? String, port)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.source = source
    }

    deinit { source?.cancel() }
}

private func ipv4Address(_ address: in_addr_t, port: UInt16) -> sockaddr_in {
    var result = sockaddr_in()
    result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    result.sin_family = sa_family_t(AF_INET)
    result.sin_port = port.bigEndian
    result.sin_addr.s_addr = address
    return result
}

private func withSocketAddress<T>(_ address: inout sockaddr_in,
                                  _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}
