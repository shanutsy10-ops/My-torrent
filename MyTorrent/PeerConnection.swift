import Foundation
import Network

/// One TCP connection to a BitTorrent peer, with an async buffered reader.
final class PeerConnection {
    let address: PeerAddress
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "mytorrent.peer", qos: .utility)

    private let lock = NSLock()
    private var buffer = Data()
    private var waiter: CheckedContinuation<Data, Error>?
    private var waiterCount = 0
    private var closed = false
    private var failure: Error?

    init(address: PeerAddress) {
        self.address = address
        self.connection = NWConnection(
            host: NWEndpoint.Host(address.host),
            port: NWEndpoint.Port(rawValue: address.port) ?? .http,
            using: .tcp
        )
    }

    func connect(timeout: TimeInterval = 12) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let box = ResumeOnce(continuation)
                    connection.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            box.resume()
                        case .failed(let error):
                            self?.markClosed(error: error)
                            box.resume(throwing: error)
                        case .cancelled:
                            self?.markClosed(error: TorrentError.cancelled)
                            box.resume(throwing: TorrentError.cancelled)
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
            group.addTask { [self] in
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                close()
                throw TorrentError.timeout
            }
            _ = try await group.next()
            group.cancelAll()
        }
        startReceiving()
    }

    func close() {
        markClosed(error: TorrentError.cancelled)
        connection.cancel()
    }

    private func markClosed(error: Error) {
        lock.lock()
        if !closed {
            closed = true
            failure = error
            let pending = waiter
            waiter = nil
            lock.unlock()
            pending?.resume(throwing: error)
        } else {
            lock.unlock()
        }
    }

    private func startReceiving() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.deliver(data)
            }
            if let error {
                self.markClosed(error: error)
                return
            }
            if isComplete {
                self.markClosed(error: TorrentError.connectionFailed)
                return
            }
            self.startReceiving()
        }
    }

    private func deliver(_ data: Data) {
        lock.lock()
        buffer.append(data)
        if let pending = waiter, buffer.count >= waiterCount {
            let result = Data(buffer.prefix(waiterCount))
            buffer.removeFirst(waiterCount)
            waiter = nil
            waiterCount = 0
            lock.unlock()
            pending.resume(returning: result)
        } else {
            lock.unlock()
        }
    }

    /// Reads exactly `count` bytes, waiting for more data if needed.
    func readExact(_ count: Int) async throws -> Data {
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if buffer.count >= count {
                let result = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                lock.unlock()
                continuation.resume(returning: result)
            } else if closed {
                let error = failure ?? TorrentError.connectionFailed
                lock.unlock()
                continuation.resume(throwing: error)
            } else {
                waiter = continuation
                waiterCount = count
                lock.unlock()
            }
        }
    }

    func send(_ data: Data) async throws {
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

    // MARK: - BitTorrent wire protocol

    /// Sends our handshake and validates the peer's reply.
    /// Returns true if the peer supports the extension protocol (BEP 10).
    func handshake(infoHash: Data) async throws -> Bool {
        var message = Data()
        message.append(UInt8(19))
        message.append(Data("BitTorrent protocol".utf8))
        var reserved = Data(count: 8)
        reserved[5] = 0x10 // extension protocol support
        message.append(reserved)
        message.append(infoHash)
        message.append(TrackerClient.peerID)
        try await send(message)

        let reply = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [self] in
                try await readExact(68)
            }
            group.addTask { [self] in
                try await Task.sleep(nanoseconds: 10_000_000_000)
                close()
                throw TorrentError.timeout
            }
            guard let result = try await group.next() else {
                throw TorrentError.timeout
            }
            group.cancelAll()
            return result
        }
        guard reply[0] == 19,
              String(decoding: reply[1..<20], as: UTF8.self) == "BitTorrent protocol",
              Data(reply[28..<48]) == infoHash else {
            throw TorrentError.connectionFailed
        }
        return reply[25] & 0x10 != 0
    }

    /// Reads one length-prefixed message. Returns nil for keep-alive.
    func readMessage() async throws -> (id: UInt8, payload: Data)? {
        let header = try await readExact(4)
        let length = Int(header.readBigEndianUInt32(at: 0))
        if length == 0 { return nil }
        guard length > 0, length < 8 * 1024 * 1024 else {
            throw TorrentError.invalidData
        }
        let body = try await readExact(length)
        return (id: body[0], payload: Data(body.dropFirst()))
    }

    func sendMessage(id: UInt8, payload: Data = Data()) async throws {
        var message = Data()
        message.appendBigEndian(UInt32(payload.count + 1))
        message.append(id)
        message.append(payload)
        try await send(message)
    }

    func sendInterested() async throws {
        try await sendMessage(id: 2)
    }

    func sendRequest(piece: Int, begin: Int, length: Int) async throws {
        var payload = Data()
        payload.appendBigEndian(UInt32(piece))
        payload.appendBigEndian(UInt32(begin))
        payload.appendBigEndian(UInt32(length))
        try await sendMessage(id: 6, payload: payload)
    }

    func sendHave(piece: Int) async throws {
        var payload = Data()
        payload.appendBigEndian(UInt32(piece))
        try await sendMessage(id: 4, payload: payload)
    }

    /// Sends the BEP 10 extended handshake.
    func sendExtendedHandshake() async throws {
        let dict = BencodeValue.dict([
            "m": .dict(["ut_metadata": .int(1)]),
            "p": .int(6881),
            "reqq": .int(250),
            "v": .bytes(Data("MyTorrent 1.2".utf8))
        ])
        var payload = Data([0])
        payload.append(dict.encoded())
        try await sendMessage(id: 20, payload: payload)
    }
}
