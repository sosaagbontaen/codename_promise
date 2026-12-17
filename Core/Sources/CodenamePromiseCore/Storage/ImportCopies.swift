import CryptoKit
import Foundation

/// Photos and videos left behind in the app's Documents folder after a journal was copied
/// in over a cable and imported.
///
/// Documents shows in Files and Finder so a journal export can be copied straight onto the
/// phone (ADR-026). The import copies every file into the journal's own store, and nothing
/// ever removed the folder it came from, so a 27 GB journal took 27 GB twice.
///
/// Removal is held to the strictest test available: a file goes only if a byte-for-byte
/// identical file is in the media store. Same size is how candidates are found; the same
/// SHA-256 is what proves it. Anything without a proven copy stays, and so does every text
/// file, since an entry's words are small and an export folder is still a readable journal
/// without its photos.
public enum ImportCopies {
    /// The extensions a journal export uses for photos and videos.
    public static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "gif", "webp", "tif", "tiff",
        "mov", "mp4", "m4v", "m4a", "mp3", "wav", "aac", "caf",
    ]

    public struct Found: Sendable, Equatable {
        /// Files with an identical copy in the journal.
        public var removable: [URL] = []
        public var removableBytes = 0
        /// Photos and videos with no identical copy: these stay.
        public var unmatched = 0
        public var unmatchedBytes = 0

        public init() {}
    }

    /// Bytes and count of the photos and videos under `documents`, without checking them.
    /// Quick, for showing a number before anyone asks for the full check.
    public static func measure(in documents: URL) -> (files: Int, bytes: Int) {
        let files = mediaFiles(in: documents)
        return (files.count, files.reduce(0) { $0 + $1.size })
    }

    /// Which of the photos and videos under `documents` already have an identical copy under
    /// one of `mediaRoots`.
    public static func find(
        in documents: URL,
        mediaRoots: [URL],
        progress: (_ done: Int, _ total: Int) -> Void = { _, _ in }
    ) -> Found {
        // Never a file of the journal's own, should its store ever sit under Documents.
        let roots = mediaRoots.map { $0.standardizedFileURL.path + "/" }
        let candidates = mediaFiles(in: documents).filter { file in
            !roots.contains { file.url.standardizedFileURL.path.hasPrefix($0) }
        }
        guard !candidates.isEmpty else { return Found() }

        // Every file in the store, by size. Only a file with a twin of the same size is worth
        // hashing at all.
        var stored: [Int: [URL]] = [:]
        for root in mediaRoots {
            for file in regularFiles(in: root) { stored[file.size, default: []].append(file.url) }
        }

        var found = Found()
        var storedHashes: [URL: Data] = [:]
        for (index, candidate) in candidates.enumerated() {
            defer { progress(index + 1, candidates.count) }
            let twins = stored[candidate.size] ?? []
            var matched = false
            if candidate.size > 0, !twins.isEmpty, let hash = sha256(of: candidate.url) {
                for twin in twins {
                    let twinHash = storedHashes[twin] ?? sha256(of: twin)
                    storedHashes[twin] = twinHash
                    if twinHash == hash { matched = true; break }
                }
            }
            if matched {
                found.removable.append(candidate.url)
                found.removableBytes += candidate.size
            } else {
                found.unmatched += 1
                found.unmatchedBytes += candidate.size
            }
        }
        return found
    }

    /// Deletes what `find` proved is already in the journal, then any folder left empty.
    /// Returns how many files went and their size.
    @discardableResult
    public static func remove(_ found: Found, under documents: URL) -> (files: Int, bytes: Int) {
        let manager = FileManager.default
        var files = 0
        var bytes = 0
        var folders = Set<URL>()
        for url in found.removable {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard (try? manager.removeItem(at: url)) != nil else { continue }
            files += 1
            bytes += size
            folders.insert(url.deletingLastPathComponent())
        }
        // Deepest first, so a year folder empties after the folders inside it.
        let root = documents.standardizedFileURL.path
        for folder in folders.sorted(by: { $0.path.count > $1.path.count }) {
            var current = folder
            while current.standardizedFileURL.path.hasPrefix(root + "/"),
                  let left = try? manager.contentsOfDirectory(atPath: current.path),
                  left.allSatisfy({ $0 == ".DS_Store" }) {
                try? manager.removeItem(at: current)
                current = current.deletingLastPathComponent()
            }
        }
        return (files, bytes)
    }

    // MARK: - Files

    private static func mediaFiles(in root: URL) -> [(url: URL, size: Int)] {
        regularFiles(in: root).filter { mediaExtensions.contains($0.url.pathExtension.lowercased()) }
    }

    private static func regularFiles(in root: URL) -> [(url: URL, size: Int)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else {
            return []
        }
        var files: [(URL, Int)] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }
            files.append((url, values.fileSize ?? 0))
        }
        return files
    }

    /// Streamed, so a 2 GB video isn't read into memory at once.
    static func sha256(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // nil or empty is the end of the file; a throw is a read that failed, and a file
            // that can't be read can't be proved to match.
            let chunk: Result<Data?, Error> = autoreleasepool { Result { try handle.read(upToCount: 4 << 20) } }
            guard case .success(let data) = chunk else { return nil }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return Data(hasher.finalize())
    }
}
