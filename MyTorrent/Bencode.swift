import Foundation

/// Minimal bencode value used for .torrent files, tracker replies and
/// peer extension messages.
enum BencodeValue {
    case int(Int64)
    case bytes(Data)
    case list([BencodeValue])
    case dict([String: BencodeValue])

    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    var bytesValue: Data? {
        if case .bytes(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        guard let data = bytesValue else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var listValue: [BencodeValue]? {
        if case .list(let value) = self { return value }
        return nil
    }

    var dictValue: [String: BencodeValue]? {
        if case .dict(let value) = self { return value }
        return nil
    }

    subscript(key: String) -> BencodeValue? {
        dictValue?[key]
    }

    func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .int(let value):
            out.append(Data("i\(value)e".utf8))
        case .bytes(let data):
            out.append(Data("\(data.count):".utf8))
            out.append(data)
        case .list(let items):
            out.append(Data("l".utf8))
            for item in items { item.encode(into: &out) }
            out.append(Data("e".utf8))
        case .dict(let dict):
            out.append(Data("d".utf8))
            for key in dict.keys.sorted() {
                BencodeValue.bytes(Data(key.utf8)).encode(into: &out)
                dict[key]?.encode(into: &out)
            }
            out.append(Data("e".utf8))
        }
    }
}

struct BencodeParser {
    let data: Data
    private(set) var index: Int = 0

    init(_ data: Data) {
        self.data = data
    }

    /// Parses one value. After parsing, `index` points just past the value,
    /// which matters for metadata messages where raw bytes follow the dict.
    mutating func parse() throws -> BencodeValue {
        guard index < data.count else { throw TorrentError.invalidData }
        let byte = data[index]
        switch byte {
        case UInt8(ascii: "i"):
            index += 1
            let end = try find(UInt8(ascii: "e"))
            let text = String(decoding: data[index..<end], as: UTF8.self)
            guard let value = Int64(text) else { throw TorrentError.invalidData }
            index = end + 1
            return .int(value)
        case UInt8(ascii: "l"):
            index += 1
            var items: [BencodeValue] = []
            while index < data.count, data[index] != UInt8(ascii: "e") {
                items.append(try parse())
            }
            guard index < data.count else { throw TorrentError.invalidData }
            index += 1
            return .list(items)
        case UInt8(ascii: "d"):
            index += 1
            var dict: [String: BencodeValue] = [:]
            while index < data.count, data[index] != UInt8(ascii: "e") {
                let keyValue = try parse()
                guard let keyData = keyValue.bytesValue,
                      let key = String(data: keyData, encoding: .utf8) else {
                    throw TorrentError.invalidData
                }
                dict[key] = try parse()
            }
            guard index < data.count else { throw TorrentError.invalidData }
            index += 1
            return .dict(dict)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let colon = try find(UInt8(ascii: ":"))
            let lengthText = String(decoding: data[index..<colon], as: UTF8.self)
            guard let length = Int(lengthText), length >= 0 else {
                throw TorrentError.invalidData
            }
            let start = colon + 1
            let end = start + length
            guard end <= data.count else { throw TorrentError.invalidData }
            index = end
            return .bytes(Data(data[start..<end]))
        default:
            throw TorrentError.invalidData
        }
    }

    private func find(_ byte: UInt8) throws -> Int {
        var i = index
        while i < data.count {
            if data[i] == byte { return i }
            i += 1
        }
        throw TorrentError.invalidData
    }
}

enum TorrentError: LocalizedError {
    case invalidData
    case invalidMagnet
    case invalidTorrentFile
    case noTrackers
    case noPeers
    case metadataFailed
    case connectionFailed
    case timeout
    case cancelled
    case detailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidData: return "Invalid torrent data."
        case .invalidMagnet: return "That magnet link is not valid."
        case .invalidTorrentFile: return "That .torrent file could not be read."
        case .noTrackers: return "This torrent has no trackers, and DHT is not supported yet."
        case .noPeers: return "No peers found. The torrent may have no seeders right now."
        case .metadataFailed: return "Could not fetch torrent info from peers. Try again later."
        case .connectionFailed: return "Peer connection failed."
        case .timeout: return "Connection timed out."
        case .cancelled: return "Cancelled."
        case .detailed(let message): return message
        }
    }
}
