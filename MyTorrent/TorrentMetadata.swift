import Foundation
import CryptoKit

struct TorrentFileEntry: Identifiable, Hashable {
    let pathComponents: [String]
    let length: Int64
    /// Offset of this file inside the torrent's concatenated data stream.
    let offset: Int64

    var id: String { pathComponents.joined(separator: "/") }
    var displayPath: String { pathComponents.joined(separator: "/") }
}

struct TorrentMetadata {
    let infoHash: Data
    let name: String
    let pieceLength: Int64
    let pieceHashes: [Data]
    let files: [TorrentFileEntry]
    let totalLength: Int64
    let trackers: [String]
    /// Raw bencoded "info" dictionary, kept so the torrent can be restored.
    let infoData: Data

    var pieceCount: Int { pieceHashes.count }
    var infoHashHex: String { infoHash.map { String(format: "%02x", $0) }.joined() }

    func length(ofPiece index: Int) -> Int64 {
        let start = Int64(index) * pieceLength
        return min(pieceLength, totalLength - start)
    }

    /// Builds metadata from a parsed "info" dictionary.
    static func fromInfo(_ info: BencodeValue, infoData: Data, trackers: [String]) throws -> TorrentMetadata {
        guard let name = info["name"]?.stringValue, !name.isEmpty,
              let pieceLength = info["piece length"]?.intValue, pieceLength > 0,
              let piecesData = info["pieces"]?.bytesValue,
              piecesData.count % 20 == 0, !piecesData.isEmpty else {
            throw TorrentError.invalidTorrentFile
        }

        var hashes: [Data] = []
        var offset = 0
        while offset < piecesData.count {
            hashes.append(Data(piecesData[offset..<(offset + 20)]))
            offset += 20
        }

        var files: [TorrentFileEntry] = []
        var runningOffset: Int64 = 0

        if let fileList = info["files"]?.listValue {
            // Multi-file torrent: files live under a folder named `name`.
            for entry in fileList {
                guard let length = entry["length"]?.intValue,
                      let pathParts = entry["path"]?.listValue else {
                    throw TorrentError.invalidTorrentFile
                }
                let parts = pathParts.compactMap { $0.stringValue }
                guard parts.count == pathParts.count, !parts.isEmpty else {
                    throw TorrentError.invalidTorrentFile
                }
                let safeParts = ([name] + parts).map { sanitize($0) }
                files.append(TorrentFileEntry(pathComponents: safeParts, length: length, offset: runningOffset))
                runningOffset += length
            }
        } else if let length = info["length"]?.intValue {
            files.append(TorrentFileEntry(pathComponents: [sanitize(name)], length: length, offset: 0))
            runningOffset = length
        } else {
            throw TorrentError.invalidTorrentFile
        }

        guard runningOffset > 0 else { throw TorrentError.invalidTorrentFile }

        let infoHash = Data(Insecure.SHA1.hash(data: infoData))
        return TorrentMetadata(
            infoHash: infoHash,
            name: name,
            pieceLength: pieceLength,
            pieceHashes: hashes,
            files: files,
            totalLength: runningOffset,
            trackers: trackers,
            infoData: infoData
        )
    }

    /// Parses a complete .torrent file.
    static func fromTorrentFile(_ data: Data) throws -> TorrentMetadata {
        var parser = BencodeParser(data)
        let root = try parser.parse()
        guard let info = root["info"] else { throw TorrentError.invalidTorrentFile }

        // Re-encode the info dict to hash it. Bencode dict keys are sorted,
        // so re-encoding a well-formed torrent reproduces the original bytes.
        let infoData = info.encoded()

        var trackers: [String] = []
        if let announce = root["announce"]?.stringValue {
            trackers.append(announce)
        }
        if let tiers = root["announce-list"]?.listValue {
            for tier in tiers {
                if let urls = tier.listValue {
                    for url in urls {
                        if let value = url.stringValue, !trackers.contains(value) {
                            trackers.append(value)
                        }
                    }
                }
            }
        }
        return try fromInfo(info, infoData: infoData, trackers: trackers)
    }

    static func sanitize(_ component: String) -> String {
        let cleaned = component
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "file" }
        return cleaned
    }
}

struct MagnetLink {
    let infoHash: Data
    let displayName: String?
    let trackers: [String]

    var infoHashHex: String { infoHash.map { String(format: "%02x", $0) }.joined() }

    static func parse(_ string: String) throws -> MagnetLink {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?"),
              let components = URLComponents(string: trimmed),
              let queryItems = components.queryItems else {
            throw TorrentError.invalidMagnet
        }

        var hash: Data?
        var name: String?
        var trackers: [String] = []

        for item in queryItems {
            guard let value = item.value else { continue }
            switch item.name {
            case "xt":
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let raw = String(value.dropFirst("urn:btih:".count))
                    hash = decodeInfoHash(raw)
                }
            case "dn":
                name = value
            case "tr":
                if !trackers.contains(value) { trackers.append(value) }
            default:
                break
            }
        }

        guard let infoHash = hash, infoHash.count == 20 else {
            throw TorrentError.invalidMagnet
        }
        return MagnetLink(infoHash: infoHash, displayName: name, trackers: trackers)
    }

    private static func decodeInfoHash(_ raw: String) -> Data? {
        if raw.count == 40 {
            var data = Data()
            var index = raw.startIndex
            while index < raw.endIndex {
                let next = raw.index(index, offsetBy: 2)
                guard let byte = UInt8(raw[index..<next], radix: 16) else { return nil }
                data.append(byte)
                index = next
            }
            return data
        }
        if raw.count == 32 {
            return base32Decode(raw.uppercased())
        }
        return nil
    }

    private static func base32Decode(_ string: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0
        var value = 0
        var out = Data()
        for character in string {
            guard let digit = alphabet.firstIndex(of: character) else { return nil }
            value = (value << 5) | digit
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((value >> bits) & 0xFF))
            }
        }
        return out
    }
}
