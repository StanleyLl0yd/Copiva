import Foundation

public enum ClipKind: Int, Equatable, Sendable {
    case text = 0
    case image = 1
    case files = 2
}

public enum ClipFormat: String, Codable, Equatable, Hashable, Sendable {
    case plainText, rtf, html, png, tiff, fileURL

    public var maximumBytes: Int {
        switch self {
        case .plainText: HistoryStore.maximumTextBytes
        case .rtf, .html: 1024 * 1024
        case .fileURL: 16 * 1024
        case .png, .tiff: ClipPayload.maximumBytes
        }
    }
}

public struct ClipRepresentation: Codable, Equatable, Sendable {
    public let format: ClipFormat
    public let data: Data

    public init(format: ClipFormat, data: Data) {
        self.format = format
        self.data = data
    }
}

public struct ClipPayload: Equatable, Sendable {
    public static let maximumBytes = 8 * 1024 * 1024
    public static let maximumEncodedBytes = maximumBytes + 64 * 1024
    public static let maximumItems = 32
    public let items: [[ClipRepresentation]]
    public let kind: ClipKind
    public let plainText: String?
    public let searchText: String

    public init(text: String) throws {
        guard !text.isEmpty, text.utf8.count <= HistoryStore.maximumTextBytes else {
            throw HistoryError.invalidText
        }
        try self.init(items: [[ClipRepresentation(format: .plainText, data: Data(text.utf8))]])
    }

    public init(items: [[ClipRepresentation]]) throws {
        guard (1...Self.maximumItems).contains(items.count) else {
            throw HistoryError.invalidPayload
        }
        var total = 0
        for item in items {
            guard !item.isEmpty, item.count <= 5,
                  Set(item.map(\.format)).count == item.count else {
                throw HistoryError.invalidPayload
            }
            for representation in item {
                let size = representation.data.count
                guard size > 0, size <= Self.maximumBytes else {
                    throw HistoryError.invalidPayload
                }
                guard size <= representation.format.maximumBytes else {
                    throw HistoryError.invalidPayload
                }
                switch representation.format {
                case .png:
                    guard representation.data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
                    else { throw HistoryError.invalidPayload }
                case .tiff:
                    let signatures: [[UInt8]] = [[0x49, 0x49, 0x2a, 0], [0x4d, 0x4d, 0, 0x2a],
                                                 [0x49, 0x49, 0x2b, 0], [0x4d, 0x4d, 0, 0x2b]]
                    guard signatures.contains(where: { representation.data.starts(with: $0) })
                    else { throw HistoryError.invalidPayload }
                default: break
                }
                total += size
                guard total <= Self.maximumBytes else { throw HistoryError.invalidPayload }
            }
        }
        if items.contains(where: { $0.contains(where: { $0.format == .fileURL }) }) {
            var names: [String] = []
            for item in items {
                guard item.count == 1, let representation = item.first,
                      representation.format == .fileURL,
                      let raw = String(data: representation.data, encoding: .utf8),
                      !raw.utf8.contains(0), let url = URL(string: raw, encodingInvalidCharacters: false),
                      url.isFileURL, url.path.hasPrefix("/"),
                      !url.path.utf8.contains(0),
                      url.user == nil, url.password == nil, url.port == nil,
                      url.query == nil, url.fragment == nil,
                      url.host == nil || url.host == "" || url.host == "localhost" else {
                    throw HistoryError.invalidPayload
                }
                let name = url.lastPathComponent
                names.append(name.isEmpty ? "/" : String(name.prefix(256)))
            }
            self.kind = .files
            self.plainText = nil
            self.searchText = names.joined(separator: "\n")
        } else {
            guard items.count == 1, let item = items.first else {
                throw HistoryError.invalidPayload
            }
            let text: String?
            if let representation = item.first(where: { $0.format == .plainText }) {
                guard let decoded = String(data: representation.data, encoding: .utf8),
                      !decoded.isEmpty else { throw HistoryError.invalidText }
                text = decoded
            } else {
                text = nil
            }
            let image = item.contains { $0.format == .png || $0.format == .tiff }
            guard image || text != nil else { throw HistoryError.invalidPayload }
            self.kind = image ? .image : .text
            self.plainText = text
            self.searchText = text ?? "Image"
        }
        self.items = items
    }

    var isPlainTextOnly: Bool {
        kind == .text && items.first?.count == 1
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(items)
        guard data.count <= Self.maximumEncodedBytes else { throw HistoryError.invalidPayload }
        return data
    }

    init(encoded: Data) throws {
        guard !encoded.isEmpty, encoded.count <= Self.maximumEncodedBytes else {
            throw HistoryError.invalidPayload
        }
        do {
            try self.init(items: PropertyListDecoder().decode([[ClipRepresentation]].self, from: encoded))
        } catch {
            throw HistoryError.invalidPayload
        }
    }
}
