import Foundation
import CryptoKit

/// Tracks which pieces are done, claimed by a peer, or still needed.
actor PieceStore {
    private(set) var completed: Set<Int> = []
    private var inProgress: Set<Int> = []
    private(set) var downloadedBytes: Int64 = 0
    let totalPieces: Int

    init(totalPieces: Int) {
        self.totalPieces = totalPieces
    }

    var isComplete: Bool { completed.count >= totalPieces }
    var completedCount: Int { completed.count }

    func markExisting(piece: Int, bytes: Int64) {
        if !completed.contains(piece) {
            completed.insert(piece)
            downloadedBytes += bytes
        }
    }

    /// Claims the lowest-numbered piece this peer has that nobody is fetching.
    func claim(available: Set<Int>) -> Int? {
        for piece in available.sorted() {
            if !completed.contains(piece), !inProgress.contains(piece) {
                inProgress.insert(piece)
                return piece
            }
        }
        return nil
    }

    func release(piece: Int) {
        inProgress.remove(piece)
    }

    func complete(piece: Int, bytes: Int64) {
        inProgress.remove(piece)
        if !completed.contains(piece) {
            completed.insert(piece)
            downloadedBytes += bytes
        }
    }
}

struct EngineSnapshot {
    let completedPieces: Int
    let totalPieces: Int
    let downloadedBytes: Int64
    let activePeers: Int
    let isComplete: Bool
}

/// Downloads one torrent from peers found through its trackers.
/// This is a small, original BitTorrent client: HTTP/UDP trackers,
/// magnet metadata exchange (BEP 9/10) and the peer wire protocol.
/// It does not support DHT or uploading/seeding yet.
final class TorrentEngine {
    let metadata: TorrentMetadata
    let downloadDirectory: URL
    private let store: PieceStore
    private let fileLock = NSLock()
    private let peerCountLock = NSLock()
    private var activePeers = 0

    private static let blockSize = 16 * 1024
    private static let maxPeers = 25

    /// Used only when a magnet link or .torrent file contains no trackers,
    /// since DHT is not supported yet.
    static let fallbackTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://explodie.org:6969/announce",
        "udp://tracker.moeking.me:6969/announce"
    ]

    init(metadata: TorrentMetadata, downloadDirectory: URL) {
        self.metadata = metadata
        self.downloadDirectory = downloadDirectory
        self.store = PieceStore(totalPieces: metadata.pieceCount)
    }

    func snapshot() async -> EngineSnapshot {
        peerCountLock.lock()
        let peers = activePeers
        peerCountLock.unlock()
        return EngineSnapshot(
            completedPieces: await store.completedCount,
            totalPieces: metadata.pieceCount,
            downloadedBytes: await store.downloadedBytes,
            activePeers: peers,
            isComplete: await store.isComplete
        )
    }

    private func changePeerCount(by delta: Int) {
        peerCountLock.lock()
        activePeers += delta
        peerCountLock.unlock()
    }

    // MARK: - Main loop

    func run() async throws {
        prepareFiles()
        await verifyExistingPieces()
        if await store.isComplete { return }

        let trackers = metadata.trackers.isEmpty ? Self.fallbackTrackers : metadata.trackers

        var round = 0
        while !(await store.isComplete) {
            try Task.checkCancellation()
            round += 1

            let downloaded = await store.downloadedBytes
            let left = metadata.totalLength - downloaded
            let peers = await TrackerClient.fetchPeers(
                trackers: trackers,
                infoHash: metadata.infoHash,
                downloaded: downloaded,
                left: left
            )

            if peers.isEmpty {
                if round >= 3 { throw TorrentError.noPeers }
                try await Task.sleep(nanoseconds: 8_000_000_000)
                continue
            }

            let before = await store.completedCount
            await downloadFromPeers(Array(peers.shuffled().prefix(Self.maxPeers)))
            if await store.isComplete { return }

            let after = await store.completedCount
            if after == before {
                if round >= 6 { throw TorrentError.noPeers }
                try await Task.sleep(nanoseconds: 8_000_000_000)
            }
        }
    }

    private func downloadFromPeers(_ peers: [PeerAddress]) async {
        await withTaskGroup(of: Void.self) { group in
            for peer in peers {
                group.addTask { [weak self] in
                    guard let self else { return }
                    await self.peerSession(address: peer)
                }
            }
            await group.waitForAll()
        }
    }

    // MARK: - One peer

    private func peerSession(address: PeerAddress) async {
        let peer = PeerConnection(address: address)
        changePeerCount(by: 1)
        defer {
            peer.close()
            changePeerCount(by: -1)
        }

        var claimedPiece: Int?
        do {
            try await peer.connect()
            _ = try await peer.handshake(infoHash: metadata.infoHash)
            try await peer.sendInterested()

            var peerPieces = Set<Int>()
            var choked = true
            var pieceBuffer = Data()
            var receivedBlocks = Set<Int>()
            var nextBlockOffset = 0
            var pendingRequests = 0
            var idleRounds = 0

            while !(await store.isComplete) {
                try Task.checkCancellation()

                // Claim a new piece when unchoked and idle.
                if !choked, claimedPiece == nil {
                    if let piece = await store.claim(available: peerPieces) {
                        claimedPiece = piece
                        pieceBuffer = Data(count: Int(metadata.length(ofPiece: piece)))
                        receivedBlocks = []
                        nextBlockOffset = 0
                        pendingRequests = 0
                        idleRounds = 0
                    } else {
                        idleRounds += 1
                        if idleRounds > 20 { break }
                    }
                }

                // Pipeline block requests for the claimed piece.
                if !choked, let piece = claimedPiece {
                    let pieceLength = Int(metadata.length(ofPiece: piece))
                    while pendingRequests < 8, nextBlockOffset < pieceLength {
                        let length = min(Self.blockSize, pieceLength - nextBlockOffset)
                        try await peer.sendRequest(piece: piece, begin: nextBlockOffset, length: length)
                        nextBlockOffset += length
                        pendingRequests += 1
                    }
                }

                guard let message = try await readWithTimeout(peer, seconds: 45) else {
                    continue // keep-alive
                }

                switch message.id {
                case 0: // choke
                    choked = true
                case 1: // unchoke
                    choked = false
                case 4: // have
                    if message.payload.count >= 4 {
                        peerPieces.insert(Int(message.payload.readBigEndianUInt32(at: 0)))
                    }
                case 5: // bitfield
                    for (byteIndex, byte) in message.payload.enumerated() {
                        for bit in 0..<8 where byte & (0x80 >> UInt8(bit)) != 0 {
                            peerPieces.insert(byteIndex * 8 + bit)
                        }
                    }
                case 7: // piece
                    guard message.payload.count >= 8 else { break }
                    let piece = Int(message.payload.readBigEndianUInt32(at: 0))
                    let begin = Int(message.payload.readBigEndianUInt32(at: 4))
                    let block = Data(message.payload.dropFirst(8))
                    pendingRequests = max(0, pendingRequests - 1)

                    guard piece == claimedPiece,
                          begin + block.count <= pieceBuffer.count else { break }
                    pieceBuffer.replaceSubrange(begin..<(begin + block.count), with: block)
                    receivedBlocks.insert(begin)

                    let expectedBlocks = (pieceBuffer.count + Self.blockSize - 1) / Self.blockSize
                    if receivedBlocks.count >= expectedBlocks {
                        let finishedPiece = piece
                        claimedPiece = nil
                        if Data(Insecure.SHA1.hash(data: pieceBuffer)) == metadata.pieceHashes[finishedPiece] {
                            writePiece(finishedPiece, data: pieceBuffer)
                            await store.complete(piece: finishedPiece, bytes: Int64(pieceBuffer.count))
                            try? await peer.sendHave(piece: finishedPiece)
                        } else {
                            await store.release(piece: finishedPiece)
                        }
                        pieceBuffer = Data()
                        receivedBlocks = []
                    }
                default:
                    break
                }
            }
        } catch {
            // Peer dropped, timed out, or the download was paused.
        }

        if let piece = claimedPiece {
            await store.release(piece: piece)
        }
    }

    private func readWithTimeout(_ peer: PeerConnection, seconds: TimeInterval) async throws -> (id: UInt8, payload: Data)? {
        try await withThrowingTaskGroup(of: (id: UInt8, payload: Data)?.self) { group in
            group.addTask {
                try await peer.readMessage()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                peer.close()
                throw TorrentError.timeout
            }
            guard let result = try await group.next() else {
                throw TorrentError.timeout
            }
            group.cancelAll()
            return result
        }
    }

    // MARK: - Files on disk

    private func fileURL(for entry: TorrentFileEntry) -> URL {
        entry.pathComponents.reduce(downloadDirectory) { $0.appendingPathComponent($1) }
    }

    private func prepareFiles() {
        let manager = FileManager.default
        for entry in metadata.files {
            let url = fileURL(for: entry)
            try? manager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !manager.fileExists(atPath: url.path) {
                manager.createFile(atPath: url.path, contents: nil)
            }
        }
    }

    private func writePiece(_ piece: Int, data: Data) {
        let pieceStart = Int64(piece) * metadata.pieceLength
        let pieceEnd = pieceStart + Int64(data.count)

        fileLock.lock()
        defer { fileLock.unlock() }

        for entry in metadata.files {
            let fileStart = entry.offset
            let fileEnd = entry.offset + entry.length
            let overlapStart = max(pieceStart, fileStart)
            let overlapEnd = min(pieceEnd, fileEnd)
            guard overlapStart < overlapEnd else { continue }

            let sliceStart = Int(overlapStart - pieceStart)
            let sliceEnd = Int(overlapEnd - pieceStart)
            let slice = Data(data[sliceStart..<sliceEnd])

            let url = fileURL(for: entry)
            if let handle = try? FileHandle(forWritingTo: url) {
                try? handle.seek(toOffset: UInt64(overlapStart - fileStart))
                try? handle.write(contentsOf: slice)
                try? handle.close()
            }
        }
    }

    /// Hashes pieces already on disk so a resumed download keeps its progress.
    private func verifyExistingPieces() async {
        for piece in 0..<metadata.pieceCount {
            if Task.isCancelled { return }
            let length = Int(metadata.length(ofPiece: piece))
            let pieceStart = Int64(piece) * metadata.pieceLength
            var buffer = Data(count: length)
            var complete = true

            for entry in metadata.files {
                let fileStart = entry.offset
                let fileEnd = entry.offset + entry.length
                let overlapStart = max(pieceStart, fileStart)
                let overlapEnd = min(pieceStart + Int64(length), fileEnd)
                guard overlapStart < overlapEnd else { continue }

                let url = fileURL(for: entry)
                guard let handle = try? FileHandle(forReadingFrom: url) else {
                    complete = false
                    break
                }
                let needed = Int(overlapEnd - overlapStart)
                try? handle.seek(toOffset: UInt64(overlapStart - fileStart))
                let chunk: Data?
                do {
                    chunk = try handle.read(upToCount: needed)
                } catch {
                    chunk = nil
                }
                try? handle.close()
                guard let chunk, chunk.count == needed else {
                    complete = false
                    break
                }
                let start = Int(overlapStart - pieceStart)
                buffer.replaceSubrange(start..<(start + needed), with: chunk)
            }

            if complete,
               Data(Insecure.SHA1.hash(data: buffer)) == metadata.pieceHashes[piece] {
                await store.markExisting(piece: piece, bytes: Int64(length))
            }
        }
    }

    // MARK: - Magnet metadata (BEP 9)

    static func fetchMetadata(for magnet: MagnetLink, onStatus: @Sendable (String) -> Void = { _ in }) async throws -> TorrentMetadata {
        let trackers = magnet.trackers.isEmpty ? fallbackTrackers : magnet.trackers
        let diagnostics = MetadataDiagnostics()
        // Fast path: public torrent cache usually has the info immediately.
        onStatus("Getting torrent info from cache…")
        do {
            return try await fetchMetadataFromCache(magnet: magnet)
        } catch {
            diagnostics.cacheResult = error.localizedDescription
            onStatus("Cache: \(diagnostics.cacheResult). Contacting \(trackers.count) tracker(s)…")
        }
        // left must not be 0 here: trackers treat that as a seeder and may
        // only return leechers, who might not have the torrent info.
        let peers = await TrackerClient.fetchPeers(
            trackers: trackers,
            infoHash: magnet.infoHash,
            downloaded: 0,
            left: 1
        )
        diagnostics.peersFound = peers.count
        onStatus("Found \(peers.count) peer(s). Asking for torrent info…")
        guard !peers.isEmpty else {
            throw TorrentError.detailed(diagnostics.summary())
        }

        // Race peers in parallel batches; the first one to deliver the
        // metadata wins, so one slow or dead peer cannot block the rest.
        let sortedPeers = peers.sorted { a, b in
            let aIsIPv4 = !a.host.contains(":")
            let bIsIPv4 = !b.host.contains(":")
            return aIsIPv4 && !bIsIPv4
        }
        let candidates = Array(sortedPeers.prefix(40))
        var index = 0
        while index < candidates.count {
            if Task.isCancelled { throw TorrentError.cancelled }
            let batch = Array(candidates[index..<min(index + 10, candidates.count)])
            index += batch.count

            let result: TorrentMetadata? = await withTaskGroup(of: TorrentMetadata?.self) { group -> TorrentMetadata? in
                for address in batch {
                    group.addTask {
                        try? await fetchMetadata(from: address, magnet: magnet, diagnostics: diagnostics)
                    }
                }
                for await metadata in group {
                    if let metadata {
                        group.cancelAll()
                        return metadata
                    }
                }
                return nil
            }
            if let result {
                // Keep the magnet's own trackers for the download itself.
                return TorrentMetadata(
                    infoHash: result.infoHash,
                    name: result.name,
                    pieceLength: result.pieceLength,
                    pieceHashes: result.pieceHashes,
                    files: result.files,
                    totalLength: result.totalLength,
                    trackers: magnet.trackers.isEmpty ? trackers : magnet.trackers,
                    infoData: result.infoData
                )
            }
        }
        // Peers would not share the info. As a last resort, ask a public
        // torrent cache for the metadata by info hash, and verify the hash
        // matches the magnet link before using it.
        throw TorrentError.detailed(diagnostics.summary())
    }

    private static func fetchMetadataFromCache(magnet: MagnetLink) async throws -> TorrentMetadata {
        let hex = magnet.infoHashHex.uppercased()
        guard let url = URL(string: "https://itorrents.net/torrent/\(hex).torrent") else {
            throw TorrentError.metadataFailed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("MyTorrent/1.2", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw TorrentError.detailed("HTTP \(code)")
        }
        let metadata = try TorrentMetadata.fromTorrentFile(data)
        guard metadata.infoHash == magnet.infoHash else {
            throw TorrentError.detailed("hash mismatch")
        }
        return TorrentMetadata(
            infoHash: metadata.infoHash,
            name: metadata.name,
            pieceLength: metadata.pieceLength,
            pieceHashes: metadata.pieceHashes,
            files: metadata.files,
            totalLength: metadata.totalLength,
            trackers: magnet.trackers.isEmpty ? fallbackTrackers : magnet.trackers,
            infoData: metadata.infoData
        )
    }

    private static func fetchMetadata(from address: PeerAddress, magnet: MagnetLink, diagnostics: MetadataDiagnostics) async throws -> TorrentMetadata {
        let peer = PeerConnection(address: address)
        defer { peer.close() }

        do {
            try await peer.connect(timeout: 8)
        } catch {
            diagnostics.record(error: "connect: \(error.localizedDescription)")
            throw error
        }
        diagnostics.connected += 1
        let supportsExtensions: Bool
        do {
            supportsExtensions = try await peer.handshake(infoHash: magnet.infoHash)
        } catch {
            diagnostics.record(error: "handshake: \(error.localizedDescription)")
            throw error
        }
        diagnostics.handshakes += 1
        guard supportsExtensions else { throw TorrentError.metadataFailed }
        try await peer.sendExtendedHandshake()
        try? await peer.sendInterested()

        var peerMetadataID: UInt8?
        var metadataSize: Int?
        var deadline = Date().addingTimeInterval(12)

        while peerMetadataID == nil || metadataSize == nil {
            guard Date() < deadline else { throw TorrentError.timeout }
            guard let message = try await readWithTimeoutStatic(peer, seconds: 12) else { continue }
            if message.id == 20, message.payload.first == 0 {
                var parser = BencodeParser(Data(message.payload.dropFirst()))
                let dict = try parser.parse()
                if let id = dict["m"]?["ut_metadata"]?.intValue {
                    peerMetadataID = UInt8(id)
                }
                if let size = dict["metadata_size"]?.intValue {
                    metadataSize = Int(size)
                }
                if peerMetadataID != nil, metadataSize != nil {
                    diagnostics.extHandshakes += 1
                }
            }
        }

        guard let extensionID = peerMetadataID,
              let totalSize = metadataSize, totalSize > 0, totalSize < 16 * 1024 * 1024 else {
            throw TorrentError.metadataFailed
        }

        let pieceCount = (totalSize + blockSize - 1) / blockSize
        var infoData = Data(count: totalSize)

        for piece in 0..<pieceCount {
            let request = BencodeValue.dict([
                "msg_type": .int(0),
                "piece": .int(Int64(piece))
            ])
            var payload = Data([extensionID])
            payload.append(request.encoded())
            try await peer.sendMessage(id: 20, payload: payload)

            deadline = Date().addingTimeInterval(12)
            var received = false
            while !received {
                guard Date() < deadline else { throw TorrentError.timeout }
                guard let message = try await readWithTimeoutStatic(peer, seconds: 12) else { continue }
                guard message.id == 20, message.payload.first == 1 else { continue }

                var parser = BencodeParser(Data(message.payload.dropFirst()))
                let dict = try parser.parse()
                guard dict["msg_type"]?.intValue == 1,
                      dict["piece"]?.intValue == Int64(piece) else { continue }

                diagnostics.metadataReplies += 1
                let body = Data(message.payload.dropFirst())
                let raw = Data(body[parser.index...])
                let start = piece * blockSize
                let end = min(start + raw.count, totalSize)
                guard end > start else { throw TorrentError.metadataFailed }
                infoData.replaceSubrange(start..<end, with: raw.prefix(end - start))
                received = true
            }
        }

        guard Data(Insecure.SHA1.hash(data: infoData)) == magnet.infoHash else {
            throw TorrentError.metadataFailed
        }
        var parser = BencodeParser(infoData)
        let info = try parser.parse()
        return try TorrentMetadata.fromInfo(info, infoData: infoData, trackers: magnet.trackers)
    }

    private static func readWithTimeoutStatic(_ peer: PeerConnection, seconds: TimeInterval) async throws -> (id: UInt8, payload: Data)? {
        try await withThrowingTaskGroup(of: (id: UInt8, payload: Data)?.self) { group in
            group.addTask { try await peer.readMessage() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                peer.close()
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


/// Counts how far metadata fetching got, so a failure screenshot shows
/// exactly which stage stopped instead of a generic error.
final class MetadataDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    var cacheResult = "not tried"
    var peersFound = 0
    private var _connected = 0
    private var _handshakes = 0
    private var _extHandshakes = 0
    private var _metadataReplies = 0
    private var _lastError = "none"

    var connected: Int {
        get { lock.lock(); defer { lock.unlock() }; return _connected }
        set { lock.lock(); _connected = newValue; lock.unlock() }
    }
    var handshakes: Int {
        get { lock.lock(); defer { lock.unlock() }; return _handshakes }
        set { lock.lock(); _handshakes = newValue; lock.unlock() }
    }
    var extHandshakes: Int {
        get { lock.lock(); defer { lock.unlock() }; return _extHandshakes }
        set { lock.lock(); _extHandshakes = newValue; lock.unlock() }
    }
    var metadataReplies: Int {
        get { lock.lock(); defer { lock.unlock() }; return _metadataReplies }
        set { lock.lock(); _metadataReplies = newValue; lock.unlock() }
    }

    func record(error: String) {
        lock.lock()
        _lastError = error
        lock.unlock()
    }

    func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "Info failed. Cache: \(cacheResult). Peers found: \(peersFound), connected: \(_connected), handshake: \(_handshakes), ext: \(_extHandshakes), replies: \(_metadataReplies). Last error: \(_lastError)"
    }
}
