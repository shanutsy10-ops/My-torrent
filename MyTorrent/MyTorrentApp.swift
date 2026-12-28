import SwiftUI

@main
struct MyTorrentApp: App {
    @StateObject private var manager = TorrentManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
                .onOpenURL { url in
                    // magnet: links opened from Safari or other apps
                    if url.scheme?.lowercased() == "magnet" {
                        manager.addMagnet(url.absoluteString)
                    } else if url.pathExtension.lowercased() == "torrent" {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        if let data = try? Data(contentsOf: url) {
                            manager.addTorrentFile(data: data)
                        }
                    }
                }
        }
    }
}
