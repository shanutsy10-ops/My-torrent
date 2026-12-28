import Foundation
import SwiftUI
import Combine

enum TorrentState: String, Codable {
    case fetchingInfo
    case downloading
    case paused
    case completed
    case failed
}

struct TorrentItem: Identifiable {
    let id: String // info hash hex
    var name: String
    var totalLength: Int64
    var downloadedBytes: Int64 = 0
    var completedPieces: Int = 0
    var totalPieces: Int = 0
    var activePeers: Int = 0
    var speedBytesPerSecond: Double = 0
    var state: TorrentState = .paused
    var errorMessage: String?
    var statusDetail: String?
    var files: [TorrentFileEntry] = []

    var progress: Double {
        guard totalLength > 0 else { return 0 }
        return min(1, Double(downloadedBytes) / Double(totalLength))
    }
}

/// What is saved to disk so torrents survive relaunching the app.
private struct SavedTorrent: Codable {
    var infoHashHex: String
    var name: String
    var magnet: String?
    var torrentFileName: String?
    var trackers: [String]
    var wasCompleted: Bool
}

@MainActor
final class TorrentManager: ObservableObject {
    @Published var items: [TorrentItem] = []
    @Published var alertMessage: String?

    private var engines: [String: TorrentEngine] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var metadataByID: [String: TorrentMetadata] = [:]
    private var saved: [String: SavedTorrent] = [:]
    private var lastSample: [String: (bytes: Int64, date: Date)] = [:]
    private var pollTask: Task<Void, Never>?

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private var storageDirectory: URL {
        let url = documentsDirectory.appendingPathComponent(".mytorrent", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    init() {
        loadSaved()
        startPolling()
    }

    // MARK: - Adding torrents

    func addMagnet(_ string: String) {
        do {
            let magnet = try MagnetLink.parse(string)
            let id = magnet.infoHashHex
            guard items.first(where: { $0.id == id }) == nil else {
                alertMessage = "That torrent is already in your list."
                return
            }
            let item = TorrentItem(
                id: id,
                name: magnet.displayName ?? "Fetching torrent info…",
                totalLength: 0,
                state: .fetchingInfo
            )
            items.insert(item, at: 0)
            saved[id] = SavedTorrent(
                infoHashHex: id,
                name: item.name,
                magnet: string.trimmingCharacters(in: .whitespacesAndNewlines),
                torrentFileName: nil,
                trackers: magnet.trackers,
                wasCompleted: false
            )
            persist()

            tasks[id] = Task { [weak self] in
                guard let self else { return }
                do {
                    let metadata = try await self.fetchMetadataWithTimeout(magnet, id: id)
                    self.register(metadata: metadata)
                    self.startDownload(id: id)
                } catch is CancellationError {
                    self.update(id: id) { $0.state = .paused }
                } catch {
                    self.update(id: id) {
                        $0.state = .failed
                        $0.errorMessage = error.localizedDescription
                    }
                }
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func addTorrentFile(data: Data) {
        do {
            let metadata = try TorrentMetadata.fromTorrentFile(data)
            let id = metadata.infoHashHex
            guard items.first(where: { $0.id == id }) == nil else {
                alertMessage = "That torrent is already in your list."
                return
            }
            let fileName = "\(id).torrent"
            try data.write(to: storageDirectory.appendingPathComponent(fileName))
            saved[id] = SavedTorrent(
                infoHashHex: id,
                name: metadata.name,
                magnet: nil,
                torrentFileName: fileName,
                trackers: metadata.trackers,
                wasCompleted: false
            )
            persist()
            register(metadata: metadata)
            startDownload(id: id)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func fetchMetadataWithTimeout(_ magnet: MagnetLink, id: String) async throws -> TorrentMetadata {
        try await withThrowingTaskGroup(of: TorrentMetadata.self) { group in
            group.addTask {
                try await TorrentEngine.fetchMetadata(for: magnet) { status in
                    Task { @MainActor [weak self] in
                        self?.update(id: id) { $0.statusDetail = status }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 75_000_000_000)
                throw TorrentError.metadataFailed
            }
            guard let result = try await group.next() else {
                throw TorrentError.metadataFailed
            }
            group.cancelAll()
            return result
        }
    }

    private func register(metadata: TorrentMetadata) {
        let id = metadata.infoHashHex
        metadataByID[id] = metadata
        engines[id] = TorrentEngine(metadata: metadata, downloadDirectory: documentsDirectory)

        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].name = metadata.name
            items[index].totalLength = metadata.totalLength
            items[index].totalPieces = metadata.pieceCount
            items[index].files = metadata.files
            items[index].errorMessage = nil
            items[index].statusDetail = nil
        } else {
            items.insert(
                TorrentItem(
                    id: id,
                    name: metadata.name,
                    totalLength: metadata.totalLength,
                    totalPieces: metadata.pieceCount,
                    state: .paused,
                    files: metadata.files
                ),
                at: 0
            )
        }
        saved[id]?.name = metadata.name
        saved[id]?.trackers = metadata.trackers
        persist()
    }

    // MARK: - Controls

    func startDownload(id: String) {
        guard let engine = engines[id] else {
            // Magnet whose info has not been fetched yet: retry fetching.
            if let magnetString = saved[id]?.magnet {
                items.removeAll { $0.id == id }
                saved.removeValue(forKey: id)
                addMagnet(magnetString)
            }
            return
        }
        tasks[id]?.cancel()
        update(id: id) {
            $0.state = .downloading
            $0.errorMessage = nil
        }
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await engine.run()
                let snapshot = await engine.snapshot()
                self.update(id: id) {
                    $0.downloadedBytes = snapshot.downloadedBytes
                    $0.completedPieces = snapshot.completedPieces
                    $0.activePeers = 0
                    $0.speedBytesPerSecond = 0
                    $0.state = snapshot.isComplete ? .completed : .paused
                }
                if snapshot.isComplete {
                    self.saved[id]?.wasCompleted = true
                    self.persist()
                }
            } catch is CancellationError {
                self.update(id: id) {
                    $0.state = .paused
                    $0.activePeers = 0
                    $0.speedBytesPerSecond = 0
                }
            } catch {
                self.update(id: id) {
                    $0.state = .failed
                    $0.errorMessage = error.localizedDescription
                    $0.activePeers = 0
                    $0.speedBytesPerSecond = 0
                }
            }
        }
    }

    func pause(id: String) {
        tasks[id]?.cancel()
        tasks.removeValue(forKey: id)
        update(id: id) {
            if $0.state != .completed { $0.state = .paused }
            $0.activePeers = 0
            $0.speedBytesPerSecond = 0
        }
    }

    func remove(id: String, deleteFiles: Bool) {
        pause(id: id)
        if deleteFiles, let metadata = metadataByID[id] {
            for entry in metadata.files {
                let url = entry.pathComponents.reduce(documentsDirectory) {
                    $0.appendingPathComponent($1)
                }
                try? FileManager.default.removeItem(at: url)
            }
            // Remove the top folder for multi-file torrents if it is empty.
            if metadata.files.count > 1, let first = metadata.files.first?.pathComponents.first {
                try? FileManager.default.removeItem(
                    at: documentsDirectory.appendingPathComponent(first))
            }
        }
        if let fileName = saved[id]?.torrentFileName {
            try? FileManager.default.removeItem(
                at: storageDirectory.appendingPathComponent(fileName))
        }
        items.removeAll { $0.id == id }
        engines.removeValue(forKey: id)
        metadataByID.removeValue(forKey: id)
        saved.removeValue(forKey: id)
        lastSample.removeValue(forKey: id)
        persist()
    }

    func fileURL(for entry: TorrentFileEntry) -> URL {
        entry.pathComponents.reduce(documentsDirectory) { $0.appendingPathComponent($1) }
    }

    private func update(id: String, _ change: (inout TorrentItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    // MARK: - Progress polling

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                await self.poll()
            }
        }
    }

    private func poll() async {
        for item in items where item.state == .downloading {
            guard let engine = engines[item.id] else { continue }
            let snapshot = await engine.snapshot()
            let now = Date()
            var speed = item.speedBytesPerSecond
            if let last = lastSample[item.id] {
                let elapsed = now.timeIntervalSince(last.date)
                if elapsed > 0 {
                    speed = Double(snapshot.downloadedBytes - last.bytes) / elapsed
                }
            }
            lastSample[item.id] = (snapshot.downloadedBytes, now)
            update(id: item.id) {
                $0.downloadedBytes = snapshot.downloadedBytes
                $0.completedPieces = snapshot.completedPieces
                $0.activePeers = snapshot.activePeers
                $0.speedBytesPerSecond = max(0, speed)
                if snapshot.isComplete { $0.state = .completed }
            }
        }
    }

    // MARK: - Persistence

    private var savedFileURL: URL {
        storageDirectory.appendingPathComponent("torrents.json")
    }

    private func persist() {
        let list = Array(saved.values)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: savedFileURL, options: .atomic)
        }
    }

    private func loadSaved() {
        guard let data = try? Data(contentsOf: savedFileURL),
              let list = try? JSONDecoder().decode([SavedTorrent].self, from: data) else {
            return
        }
        for entry in list {
            saved[entry.infoHashHex] = entry
            if let fileName = entry.torrentFileName,
               let torrentData = try? Data(contentsOf: storageDirectory.appendingPathComponent(fileName)),
               let metadata = try? TorrentMetadata.fromTorrentFile(torrentData) {
                register(metadata: metadata)
                if entry.wasCompleted {
                    update(id: entry.infoHashHex) {
                        $0.state = .completed
                        $0.downloadedBytes = $0.totalLength
                        $0.completedPieces = $0.totalPieces
                    }
                }
            } else {
                items.insert(
                    TorrentItem(
                        id: entry.infoHashHex,
                        name: entry.name,
                        totalLength: 0,
                        state: entry.wasCompleted ? .completed : .paused
                    ),
                    at: 0
                )
            }
        }
    }
}
