import Foundation

/// Actor that owns all file I/O for import workflows so that `Data(contentsOf:)`
/// and `Data.write(to:)` never block the MainActor.
///
/// By moving these operations off-MainActor, the UI remains responsive during
/// OPML imports (especially large files with thousands of sources) and while
/// persisting imported-source state.
actor ImportFileStore {

    /// Read a file with an optional byte ceiling. Returns an error instead of
    /// loading, e.g., a gigabyte binary pretending to be OPML into memory.
    func read(url: URL, maxBytes: Int = 10_485_760) throws -> Data {
        let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey])
        if let fileSize = resourceValues.fileSize, fileSize > maxBytes {
            throw ImportFileError.fileTooLarge(url: url, size: fileSize, limit: maxBytes)
        }
        return try Data(contentsOf: url)
    }
}

enum ImportFileError: LocalizedError, Equatable {
    case fileTooLarge(url: URL, size: Int, limit: Int)

    var errorDescription: String? {
        switch self {
        case let .fileTooLarge(url, size, limit):
            let sizeMB = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let limitMB = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            return "\(url.lastPathComponent) is \(sizeMB) — exceeds the \(limitMB) import limit."
        }
    }
}
