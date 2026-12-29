import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var manager: TorrentManager
    @State private var showingAddMagnet = false
    @State private var showingFileImporter = false
    @State private var magnetText = ""
    @State private var itemToDelete: TorrentItem?

    var body: some View {
        NavigationStack {
            Group {
                if manager.items.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(manager.items) { item in
                            NavigationLink {
                                TorrentDetailView(itemID: item.id)
                            } label: {
                                TorrentRow(item: item)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    itemToDelete = item
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                if item.state == .downloading || item.state == .fetchingInfo {
                                    Button {
                                        manager.pause(id: item.id)
                                    } label: {
                                        Label("Pause", systemImage: "pause.fill")
                                    }
                                    .tint(.orange)
                                } else if item.state != .completed {
                                    Button {
                                        manager.startDownload(id: item.id)
                                    } label: {
                                        Label("Start", systemImage: "play.fill")
                                    }
                                    .tint(.green)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("MyTorrent v1.7")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            magnetText = UIPasteboard.general.string ?? ""
                            showingAddMagnet = true
                        } label: {
                            Label("Add Magnet Link", systemImage: "link")
                        }
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Open .torrent File", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                    }
                }
            }
            .sheet(isPresented: $showingAddMagnet) {
                addMagnetSheet
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        manager.addTorrentFile(data: data)
                    }
                }
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { manager.alertMessage != nil },
                    set: { if !$0 { manager.alertMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { manager.alertMessage = nil }
            } message: {
                Text(manager.alertMessage ?? "")
            }
            .confirmationDialog(
                "Delete this torrent?",
                isPresented: Binding(
                    get: { itemToDelete != nil },
                    set: { if !$0 { itemToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Torrent Only") {
                    if let item = itemToDelete { manager.remove(id: item.id, deleteFiles: false) }
                    itemToDelete = nil
                }
                Button("Delete Torrent and Files", role: .destructive) {
                    if let item = itemToDelete { manager.remove(id: item.id, deleteFiles: true) }
                    itemToDelete = nil
                }
                Button("Cancel", role: .cancel) { itemToDelete = nil }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("No torrents yet")
                .font(.title3.bold())
            Text("Tap + to add a magnet link or a .torrent file.\nDownloads are saved in the Files app.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                magnetText = UIPasteboard.general.string ?? ""
                showingAddMagnet = true
            } label: {
                Label("Add Magnet Link", systemImage: "link")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    private var addMagnetSheet: some View {
        NavigationStack {
            Form {
                Section("Magnet Link") {
                    TextField("magnet:?xt=urn:btih:…", text: $magnetText, axis: .vertical)
                        .lineLimit(3...6)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section {
                    Button("Paste from Clipboard") {
                        magnetText = UIPasteboard.general.string ?? ""
                    }
                }
            }
            .navigationTitle("Add Torrent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingAddMagnet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        manager.addMagnet(magnetText)
                        magnetText = ""
                        showingAddMagnet = false
                    }
                    .disabled(!magnetText.lowercased().contains("magnet:?"))
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct TorrentRow: View {
    let item: TorrentItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.name)
                .font(.headline)
                .lineLimit(2)

            ProgressView(value: item.progress)
                .tint(progressColor)

            HStack(spacing: 8) {
                Text(statusText)
                Spacer()
                if item.totalLength > 0 {
                    Text("\(formatBytes(item.downloadedBytes)) / \(formatBytes(item.totalLength))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let detail = item.statusDetail, item.state == .fetchingInfo {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = item.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    private var progressColor: Color {
        switch item.state {
        case .completed: return .green
        case .failed: return .red
        case .paused: return .orange
        default: return .blue
        }
    }

    private var statusText: String {
        switch item.state {
        case .fetchingInfo:
            return "Fetching torrent info…"
        case .downloading:
            let percent = Int(item.progress * 100)
            return "\(percent)% • \(formatSpeed(item.speedBytesPerSecond)) • \(item.activePeers) peers"
        case .paused:
            return "Paused • \(Int(item.progress * 100))%"
        case .completed:
            return "Completed"
        case .failed:
            return "Failed — swipe right to retry"
        }
    }
}

struct TorrentDetailView: View {
    @EnvironmentObject private var manager: TorrentManager
    let itemID: String

    private var item: TorrentItem? {
        manager.items.first { $0.id == itemID }
    }

    var body: some View {
        Group {
            if let item {
                List {
                    Section {
                        TorrentRow(item: item)
                        if item.state == .downloading || item.state == .fetchingInfo {
                            Button(role: .destructive) {
                                manager.pause(id: item.id)
                            } label: {
                                Label("Pause Download", systemImage: "pause.fill")
                            }
                        } else if item.state != .completed {
                            Button {
                                manager.startDownload(id: item.id)
                            } label: {
                                Label("Start Download", systemImage: "play.fill")
                            }
                        }
                    }

                    if item.totalPieces > 0 {
                        Section("Details") {
                            LabeledContent("Size", value: formatBytes(item.totalLength))
                            LabeledContent("Downloaded", value: formatBytes(item.downloadedBytes))
                            LabeledContent("Pieces", value: "\(item.completedPieces) / \(item.totalPieces)")
                            LabeledContent("Peers", value: "\(item.activePeers)")
                        }
                    }

                    if !item.files.isEmpty {
                        Section("Files") {
                            ForEach(item.files) { file in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.displayPath)
                                            .font(.subheadline)
                                            .lineLimit(2)
                                        Text(formatBytes(file.length))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if item.state == .completed {
                                        ShareLink(item: manager.fileURL(for: file)) {
                                            Image(systemName: "square.and.arrow.up")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Section {
                        Text("Keep the app open while downloading. iOS pauses network activity when the app is closed for a long time; your progress is saved and resumes when you return.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                Text("Torrent not found.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func formatSpeed(_ bytesPerSecond: Double) -> String {
    if bytesPerSecond < 1 { return "0 KB/s" }
    return ByteCountFormatter.string(
        fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
}
