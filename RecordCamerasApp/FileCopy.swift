import CryptoKit
import Foundation
import Network

// Copies the clients' recordings to the sync server, when the server asks for it.
// Same protocol as the Python app; see recordcameras/file_copy.py for the messages.

enum FileCopy {
    static let chunk = 1 << 20
    static let retryDelay: TimeInterval = 5
    static let spareDisk: Int64 = 500 << 20  // leave this much free on the server
    static let extensions: Set<String> = ["mp4", "mov", "mkv"]
    private static let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)

    /// Whether `name`, received from the network, can be used as one file or folder name.
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && !name.hasPrefix(".") && !name.hasSuffix(".") && !name.hasSuffix(" ")
            && name.rangeOfCharacter(from: forbidden) == nil
    }

    /// A computer's name as a folder name.
    static func folderName(_ name: String) -> String {
        let clean = String(name.components(separatedBy: forbidden).joined(separator: "_").prefix(120))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return clean.isEmpty ? "PC" : clean
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try file.read(upToCount: chunk), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        return hex(hash.finalize())
    }
}

/// A problem worth showing to the user as is.
struct CopyError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A TCP connection to read and write in sequence. Cancelling the connection ends any wait.
private final class Stream {
    let connection: NWConnection
    private var buffer = Data()

    init(_ connection: NWConnection) { self.connection = connection }

    func open() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            var waiting = true
            connection.stateUpdateHandler = { state in  // always on the connection's own serial queue
                guard waiting else { return }
                switch state {
                case .ready: waiting = false; done.resume()
                case .waiting(let error), .failed(let error): waiting = false; done.resume(throwing: error)
                case .cancelled: waiting = false; done.resume(throwing: CopyError("connection lost"))
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "copy"))
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    func send(_ message: [String: Any]) async throws { try await send(SyncProtocol.encode(message)) }

    /// Between 1 and `max` bytes.
    func read(max: Int) async throws -> Data {
        if buffer.isEmpty { buffer = try await receive() }
        let data = Data(buffer.prefix(max))
        buffer = Data(buffer.dropFirst(max))
        return data
    }

    func readMessage() async throws -> [String: Any] {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[(end + 1)...])
                guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw CopyError("unexpected message")
                }
                return message
            }
            guard buffer.count < 65536 else { throw CopyError("unexpected message") }
            buffer.append(try await receive())
        }
    }

    private func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: FileCopy.chunk) { data, _, _, error in
                if let data, !data.isEmpty { done.resume(returning: data) }
                else { done.resume(throwing: error ?? CopyError("connection lost")) }
            }
        }
    }
}

// MARK: - Server side

/// Saves the clients' files. Used from the main queue; the copying itself runs in the background.
final class FileReceiver {
    private let sessionFolder: (String) -> URL
    private let onReceived: (URL) -> Void
    private var listener: NWListener?
    private var peers: Set<String> = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private static let placing = NSLock()

    /// The callbacks are called on the main queue.
    init(sessionFolder: @escaping (String) -> URL, onReceived: @escaping (URL) -> Void,
         onError: @escaping (String) -> Void) {
        self.sessionFolder = sessionFolder
        self.onReceived = onReceived
        let failed: (Error) -> Void = {
            onError("Can't listen on port \(SyncProtocol.copyPort): \($0.localizedDescription)")
        }
        do {
            let listener = try NWListener(using: SyncProtocol.tcp(),
                                          on: NWEndpoint.Port(rawValue: SyncProtocol.copyPort)!)
            listener.stateUpdateHandler = { if case .failed(let error) = $0 { failed(error) } }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            DispatchQueue.main.async { failed(error) }
        }
    }

    /// Only computers connected as sync clients may send files. Hangs up on those that left.
    func setPeers(_ addresses: Set<String>) {
        peers = addresses
        for connection in connections.values where !peers.contains(SyncProtocol.address(of: connection.endpoint)) {
            connection.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard peers.contains(SyncProtocol.address(of: connection.endpoint)) else { return connection.cancel() }
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        Task.detached { [weak self] in
            let stream = Stream(connection)
            do {
                try await stream.open()
                let url = try await Self.receive(stream) { session in
                    await MainActor.run { self?.sessionFolder(session) }
                }
                try? await stream.send(["type": "done"])
                await MainActor.run { self?.onReceived(url) }
            } catch {
                try? await stream.send(["type": "error", "message": error.localizedDescription])
            }
            connection.cancel()
            await MainActor.run { _ = self?.connections.removeValue(forKey: key) }
        }
    }

    private static func receive(_ stream: Stream, folderFor: (String) async -> URL?) async throws -> URL {
        let head = try await stream.readMessage()
        guard head["type"] as? String == "file", let session = head["session"] as? String,
              let name = head["name"] as? String, let size = head["size"] as? Int64, size >= 0,
              FileCopy.isSafeName(session), FileCopy.isSafeName(name),
              FileCopy.extensions.contains((name as NSString).pathExtension.lowercased()) else {
            throw CopyError("the server refused the file name")
        }
        guard let sessionFolder = await folderFor(session) else { throw CopyError("the server is closing") }
        let folder = sessionFolder.appendingPathComponent(FileCopy.folderName(head["client"] as? String ?? ""))
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let free = try files.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? Int64 ?? .max
        guard free >= size.addingReportingOverflow(FileCopy.spareDisk).partialValue else {
            throw CopyError("not enough disk space on the server")
        }

        let part = folder.appendingPathComponent(".\(name).\(UUID().uuidString.prefix(8)).part")
        guard files.createFile(atPath: part.path, contents: nil) else {
            throw CopyError("the server could not save the file")
        }
        defer { try? files.removeItem(at: part) }  // already renamed if all went well
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        try await stream.send(["type": "ready"])
        var hash = SHA256(), left = size
        while left > 0 {
            let data = try await stream.read(max: Int(min(Int64(FileCopy.chunk), left)))
            try out.write(contentsOf: data)
            hash.update(data: data)
            left -= Int64(data.count)
        }
        let digest = FileCopy.hex(hash.finalize())
        guard try await stream.readMessage()["sha256"] as? String == digest else {
            throw CopyError("the file was damaged on the way")
        }
        try out.close()
        return try place(part, at: folder.appendingPathComponent(name), size: size, digest: digest)
    }

    /// Gives a complete file its final name, never overwriting a different file.
    private static func place(_ part: URL, at target: URL, size: Int64, digest: String) throws -> URL {
        placing.lock()
        defer { placing.unlock() }
        let files = FileManager.default
        var url = target, n = 2
        while files.fileExists(atPath: url.path) {
            // Sent again because the client missed our "done".
            if try files.attributesOfItem(atPath: url.path)[.size] as? Int64 == size,
               try FileCopy.sha256(url) == digest { return url }
            url = target.deletingLastPathComponent().appendingPathComponent(
                "\(target.deletingPathExtension().lastPathComponent) (\(n)).\(target.pathExtension)")
            n += 1
        }
        try files.moveItem(at: part, to: url)
        return url
    }

    func close() {
        listener?.newConnectionHandler = nil
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
    }
}

// MARK: - Client side

struct PendingFile: Equatable {
    let url: URL
    let session: String
}

/// Sends queued files one at a time, and keeps trying until the server has them.
/// Used from the main queue; the copying itself runs in the background.
final class FileSender {
    struct Target: Equatable {
        let host: String
        let port: UInt16
    }

    private(set) var pending: [PendingFile]
    private(set) var error: String?
    /// Of the current file, 0 to 1.
    private(set) var progress = 0.0
    var onChange: () -> Void = {}
    /// True while recording: copying would compete for disk and network.
    var isPaused: () -> Bool = { false }
    private let clientName: String
    private var target: Target?
    private var connection: NWConnection?
    private var isBusy = false
    private var retryAt = Date.distantPast
    private var isClosed = false

    init(clientName: String, pending: [PendingFile]) {
        self.clientName = clientName
        self.pending = pending
    }

    func add(_ file: PendingFile) {
        pending.append(file)
        onChange()
        next()
    }

    /// Where to send, or nil while there's no server that wants files.
    func setTarget(_ target: Target?) {
        guard target != self.target else { return }
        self.target = target
        retryAt = .distantPast
        connection?.cancel()
        next()
    }

    private func next() {
        guard !isBusy, !isClosed, let file = pending.first, let target else { return }
        let wait = retryAt.timeIntervalSinceNow
        guard wait <= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05) { [weak self] in self?.next() }
            return
        }
        isBusy = true
        let connection = NWConnection(host: NWEndpoint.Host(target.host),
                                      port: NWEndpoint.Port(rawValue: target.port)!, using: SyncProtocol.tcp())
        self.connection = connection
        Task.detached { [weak self, clientName] in
            var failure: Error?
            do {
                try await Self.send(file, as: clientName, over: Stream(connection), waitWhilePaused: {
                    while await MainActor.run(body: { self.map { $0.isPaused() && !$0.isClosed } ?? false }) {
                        try await Task.sleep(nanoseconds: 200_000_000)
                    }
                }, onProgress: { value in
                    DispatchQueue.main.async {
                        self?.progress = value
                        self?.onChange()
                    }
                })
            } catch { failure = error }
            connection.cancel()
            let result = failure
            await MainActor.run { self?.finished(file, result) }
        }
    }

    private func finished(_ file: PendingFile, _ failure: Error?) {
        isBusy = false
        connection = nil
        progress = 0
        error = nil
        let name = file.url.lastPathComponent
        if let failure {
            pending.removeAll { $0 == file }
            if FileManager.default.fileExists(atPath: file.url.path) {
                error = "\(name): \(failure.localizedDescription)"
                pending.append(file)  // let the others through meanwhile
            } else {
                error = "\(name) is no longer on this Mac"
            }
            retryAt = Date().addingTimeInterval(FileCopy.retryDelay)
        } else {
            pending.removeAll { $0 == file }
        }
        guard !isClosed else { return }
        onChange()
        next()
    }

    private static func send(_ file: PendingFile, as client: String, over stream: Stream,
                             waitWhilePaused: () async throws -> Void,
                             onProgress: (Double) -> Void) async throws {
        try await waitWhilePaused()
        let input = try FileHandle(forReadingFrom: file.url)
        defer { try? input.close() }
        let size = Int64(try input.seekToEnd())
        try input.seek(toOffset: 0)
        try await stream.open()
        try await stream.send(["type": "file", "client": client, "session": file.session,
                               "name": file.url.lastPathComponent, "size": size])
        try await expect("ready", from: stream)
        var hash = SHA256(), sent: Int64 = 0, shown = Date.distantPast
        while sent < size {
            try await waitWhilePaused()
            guard let data = try input.read(upToCount: Int(min(Int64(FileCopy.chunk), size - sent))), !data.isEmpty else {
                throw CopyError("the file changed while it was being sent")
            }
            try await stream.send(data)
            hash.update(data: data)
            sent += Int64(data.count)
            if Date().timeIntervalSince(shown) > 0.5 {
                shown = Date()
                onProgress(Double(sent) / Double(size))
            }
        }
        try await stream.send(["type": "end", "sha256": FileCopy.hex(hash.finalize())])
        try await expect("done", from: stream)
    }

    private static func expect(_ type: String, from stream: Stream) async throws {
        let answer = try await stream.readMessage()
        if answer["type"] as? String == "error" {
            throw CopyError(answer["message"] as? String ?? "refused by the server")
        }
        guard answer["type"] as? String == type else { throw CopyError("unexpected answer from the server") }
    }

    func close() {
        isClosed = true
        connection?.cancel()
    }
}
