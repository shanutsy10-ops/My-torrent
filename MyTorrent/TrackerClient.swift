import Foundation
import Network

struct PeerAddress: Hashable {
    let host: String
    let port: UInt16
}

enum TrackerClient {
    static let peerID: Data = {
        var id = Data("-MT1000-".utf8)
        while id.count < 20 {
            id.append(UInt8.random(in: 48...57))
        }
        return id
    }()

    /// Announces to every tracker and merges the peer lists.
    static func fetchPeers(
        trackers: [String],
        infoHash: Data,
        downloaded: Int64,
        left: Int64
    ) async -> [PeerAddress] {
        var peers = Set<PeerAddress>()
        await withTaskGroup(of: [PeerAddress].self) { group in
            for tracker in trackers.prefix(12) {
                group.addTask {
                    do {
                        if tracker.lowercased().hasPrefix("udp://") {
                            return try await announceUDP(
                                tracker: tracker, infoHash: infoHash,
                                downloaded: downloaded, left: left)
                        } else {
                            return try await announceHTTP(
                                tracker: tracker, infoHash: infoHash,
                                downloaded: downloaded, left: left)
                        }
                    } catch {
                        return []
                    }
                }
            }
            for await result in group {
                peers.formUnion(result)
            }
        }
        return Array(peers)
    }

    // MARK: - HTTP tracker

    private static func announceHTTP(
        tracker: String, infoHash: Data, downloaded: Int64, left: Int64
    ) async throws -> [PeerAddress] {
        func percentEncode(_ data: Data) -> String {
            data.map { byte -> String in
                // ASCII letters/digits only. Checking Unicode alphanumerics
                // here would let bytes like 0xFB (û) through unencoded,
                // corrupting the info hash sent to HTTP trackers.
                let isASCIIAlphanumeric = (48...57).contains(byte)
                    || (65...90).contains(byte)
                    || (97...122).contains(byte)
                if isASCIIAlphanumeric || "-_.~".contains(Character(UnicodeScalar(byte))) {
                    return String(Character(UnicodeScalar(byte)))
                }
                return String(format: "%%%02X", byte)
            }.joined()
        }

        let separator = tracker.contains("?") ? "&" : "?"
        let query = [
            "info_hash=\(percentEncode(infoHash))",
            "peer_id=\(percentEncode(peerID))",
            "port=6881",
            "uploaded=0",
            "downloaded=\(downloaded)",
            "left=\(left)",
            "compact=1",
            "numwant=80",
            "event=started"
        ].joined(separator: "&")

        guard let url = URL(string: tracker + separator + query) else {
            throw TorrentError.invalidData
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("MyTorrent/1.0", forHTTPHeaderField: "User-Agent")

        let (data, _) = try await URLSession.shared.data(for: request)
        var parser = BencodeParser(data)
        let root = try parser.parse()
        if root["failure reason"] != nil { return [] }

        var peers: [PeerAddress] = []
        if let compact = root["peers"]?.bytesValue {
            peers.append(contentsOf: parseCompactPeers(compact))
        } else if let list = root["peers"]?.listValue {
            for entry in list {
                if let ip = entry["ip"]?.stringValue,
                   let port = entry["port"]?.intValue, port > 0, port < 65536 {
                    peers.append(PeerAddress(host: ip, port: UInt16(port)))
                }
            }
        }
        if let compact6 = root["peers6"]?.bytesValue {
            peers.append(contentsOf: parseCompactPeers6(compact6))
        }
        return peers
    }

    private static func parseCompactPeers(_ data: Data) -> [PeerAddress] {
        var peers: [PeerAddress] = []
        var i = 0
        while i + 6 <= data.count {
            let host = "\(data[i]).\(data[i + 1]).\(data[i + 2]).\(data[i + 3])"
            let port = UInt16(data[i + 4]) << 8 | UInt16(data[i + 5])
            if port > 0 { peers.append(PeerAddress(host: host, port: port)) }
            i += 6
        }
        return peers
    }

    private static func parseCompactPeers6(_ data: Data) -> [PeerAddress] {
        var peers: [PeerAddress] = []
        var i = 0
        while i + 18 <= data.count {
            var groups: [String] = []
            for g in 0..<8 {
                let value = UInt16(data[i + g * 2]) << 8 | UInt16(data[i + g * 2 + 1])
                groups.append(String(value, radix: 16))
            }
            let port = UInt16(data[i + 16]) << 8 | UInt16(data[i + 17])
            if port > 0 {
                peers.append(PeerAddress(host: groups.joined(separator: ":"), port: port))
            }
            i += 18
        }
        return peers
    }

    // MARK: - UDP tracker (BEP 15)

    private static func announceUDP(
        tracker: String, infoHash: Data, downloaded: Int64, left: Int64
    ) async throws -> [PeerAddress] {
        guard let components = URLComponents(string: tracker),
              let host = components.host else {
            throw TorrentError.invalidData
        }
        let port = UInt16(components.port ?? 80)
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? .http,
            using: .udp
        )
        defer { connection.cancel() }

        try await start(connection)

        // Connect request
        let connectTransaction = UInt32.random(in: 0...UInt32.max)
        var connect = Data()
        connect.appendBigEndian(UInt64(0x41727101980))
        connect.appendBigEndian(UInt32(0))
        connect.appendBigEndian(connectTransaction)
        try await send(connection, connect)
        let connectReply = try await receive(connection, timeout: 6)
        guard connectReply.count >= 16,
              connectReply.readBigEndianUInt32(at: 0) == 0,
              connectReply.readBigEndianUInt32(at: 4) == connectTransaction else {
            throw TorrentError.connectionFailed
        }
        let connectionID = connectReply.readBigEndianUInt64(at: 8)

        // Announce request
        let announceTransaction = UInt32.random(in: 0...UInt32.max)
        var announce = Data()
        announce.appendBigEndian(connectionID)
        announce.appendBigEndian(UInt32(1))
        announce.appendBigEndian(announceTransaction)
        announce.append(infoHash)
        announce.append(peerID)
        announce.appendBigEndian(UInt64(0))                       // downloaded
        announce.appendBigEndian(UInt64(bitPattern: left))        // left
        announce.appendBigEndian(UInt64(0))                       // uploaded
        announce.appendBigEndian(UInt32(2))                       // event: started
        announce.appendBigEndian(UInt32(0))                       // IP
        announce.appendBigEndian(UInt32.random(in: 0...UInt32.max)) // key
        announce.appendBigEndian(Int32(-1))                       // numwant
        announce.appendBigEndian(UInt16(6881))                    // port
        try await send(connection, announce)
        let reply = try await receive(connection, timeout: 6)
        guard reply.count >= 20,
              reply.readBigEndianUInt32(at: 0) == 1,
              reply.readBigEndianUInt32(at: 4) == announceTransaction else {
            throw TorrentError.connectionFailed
        }
        return parseCompactPeers(Data(reply.dropFirst(20)))
    }

    private static func start(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = ResumeOnce(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.resume()
                case .failed(let error):
                    box.resume(throwing: error)
                case .cancelled:
                    box.resume(throwing: TorrentError.cancelled)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
        }
    }

    private static func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func receive(_ connection: NWConnection, timeout: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    connection.receiveMessage { data, _, _, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let data {
                            continuation.resume(returning: data)
                        } else {
                            continuation.resume(throwing: TorrentError.connectionFailed)
                        }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                connection.cancel()
                throw TorrentError.timeout
            }
            guard let result = try await group.next() else {
                throw TorrentError.timeout
            }
            group.cancelAll()
            return result
        }
    }
}

/// Guards a continuation so it is resumed exactly once.
final class ResumeOnce {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: Int32) {
        appendBigEndian(UInt32(bitPattern: value))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        guard count >= offset + 4 else { return 0 }
        return UInt32(self[offset]) << 24
            | UInt32(self[offset + 1]) << 16
            | UInt32(self[offset + 2]) << 8
            | UInt32(self[offset + 3])
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        guard count >= offset + 8 else { return 0 }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(self[offset + i])
        }
        return value
    }
}
