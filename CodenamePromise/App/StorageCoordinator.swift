import AVFoundation
import CodenamePromiseCore
import Foundation
import Observation
import OSLog
import SwiftData
import UIKit

private let log = Logger(subsystem: "com.codenamepromise.journal", category: "storage")

/// How much room the journal takes, and the two ways to give some back (ADR-026).
///
/// Videos were kept exactly as the camera wrote them, which on one phone came to 63 GB of the
/// app's 90. They're re-saved at 1080p HEVC, one at a time, each original replaced only
/// once its smaller copy has been checked: it plays, it's as long, it has its sound, and it's
/// meaningfully smaller (`VideoShrink`). The first run over a whole journal is asked for,
/// since it takes a while and is best done plugged in; after it, new videos are done as they
/// arrive.
///
/// And a journal copied in over the cable left its whole folder behind in Documents after the
/// import copied it in. `ImportCopies` removes only files with a byte-identical copy in the
/// journal.
@MainActor
@Observable
final class StorageCoordinator {
    struct Usage: Equatable {
        var videos = 0
        var videoCount = 0
        var photos = 0
        var photoCount = 0
        var recordings = 0
        var importCopies = 0
        var importCopyCount = 0
        var other = 0

        var total: Int { videos + photos + recordings + importCopies + other }
    }

    enum Shrinking: Equatable {
        case idle
        case running(done: Int, of: Int, freed: Int)
        /// `stopped` says why it ended before every video was looked at; the ones left are
        /// tried again next time.
        case finished(shrunk: Int, freed: Int, stopped: Stop?)
    }

    enum Stop: Equatable {
        /// Tapped Stop.
        case asked
        /// Videos couldn't be saved again, which is what happens when iOS pauses the encoder.
        case failures
        /// The phone ran short of free space for the next copy.
        case lowSpace
    }

    private enum Outcome { case saved(Int), kept, failed, lowSpace }

    enum Cleaning: Equatable {
        case idle
        case checking(done: Int, of: Int)
        case finished(files: Int, bytes: Int, kept: Int)
    }

    private(set) var usage: Usage?
    private(set) var shrinking = Shrinking.idle
    private(set) var cleaning = Cleaning.idle
    /// Videos not looked at yet, and how much room they take.
    private(set) var videosToCheck = 0
    private(set) var bytesToCheck = 0
    /// What the journal's videos are, read when the Storage page opens.
    private(set) var census: VideoCensus?
    /// Progress through reading them, while it runs.
    private(set) var censusRead: (done: Int, of: Int)?
    private var censusTask: Task<Void, Never>?

    private let store: DraftStore
    private let fileStore: MediaFileStore
    private let ledger = VideoShrinkLedger()
    private var stopRequested = false
    private var autoTask: Task<Void, Never>?

    /// Set once a whole-journal run has been asked for; from then on new videos are shrunk
    /// as they come in.
    private static let autoKey = "storage.shrinkNewVideos"
    private var shrinksNewVideos: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoKey) }
    }

    init(store: DraftStore, fileStore: MediaFileStore) {
        self.store = store
        self.fileStore = fileStore
    }

    /// Shrinking while the import folder still holds copies of the journal's videos frees
    /// nothing: the two share their bytes, so the new copy only adds to them (ADR-026).
    var importCopiesInTheWay: Bool { (usage?.importCopies ?? 0) > 0 }

    var isWorking: Bool {
        if case .running = shrinking { return true }
        if case .checking = cleaning { return true }
        return false
    }

    static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private var mediaRoots: [URL] { [fileStore.root] + fileStore.previousRoots }

    // MARK: - Measuring

    func measure() async {
        let roots = mediaRoots
        let documents = Self.documents
        let usage = await Task.detached(priority: .utility) {
            var usage = Usage()
            for root in roots {
                for (url, size) in Self.files(in: root) {
                    switch url.pathExtension.lowercased() {
                    case "mov", "mp4", "m4v": usage.videos += size; usage.videoCount += 1
                    case "m4a", "caf", "wav", "aac", "mp3": usage.recordings += size
                    case "jpg", "jpeg", "heic", "heif", "png", "gif", "webp", "tif", "tiff":
                        usage.photos += size; usage.photoCount += 1
                    default: usage.other += size
                    }
                }
            }
            if let documents {
                let copies = ImportCopies.measure(in: documents)
                usage.importCopies = copies.bytes
                usage.importCopyCount = copies.files
            }
            // The search index and the like, beside the media.
            if let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
                let names = (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
                for url in names where url.lastPathComponent != "Media" {
                    usage.other += Self.files(in: url).reduce(0) { $0 + $1.1 }
                    usage.other += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                }
            }
            return usage
        }.value
        self.usage = usage
        let pending = pendingVideos()
        videosToCheck = pending.count
        bytesToCheck = pending.reduce(0) { $0 + (fileStore.sizeBytes(of: $1.relativePath) ?? 0) }
    }

    nonisolated private static func files(in root: URL) -> [(URL, Int)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var files: [(URL, Int)] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            files.append((url, values.fileSize ?? 0))
        }
        return files
    }

    // MARK: - Videos

    private struct Pending: Sendable {
        let id: UUID
        let relativePath: String
    }

    /// Every video in the journal, trashed entries' too, that hasn't been looked at at its
    /// current size.
    private func pendingVideos() -> [Pending] {
        let video = MediaKind.video.rawValue
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.kindRaw == video })
        let items = (try? store.context.fetch(descriptor)) ?? []
        return items.compactMap { item in
            let path = item.relativePath
            guard let size = fileStore.sizeBytes(of: path), size > 0 else { return nil }
            return ledger.isChecked(path, bytes: size) ? nil : Pending(id: item.id, relativePath: path)
        }
    }

    /// The whole journal's videos, as one job with its progress on the Lock Screen.
    func shrinkAll() async {
        guard !isWorking else { return }
        await measure()
        guard !importCopiesInTheWay else { return }
        autoTask?.cancel()
        await autoTask?.value
        stopRequested = false
        shrinksNewVideos = true
        let pending = pendingVideos()
        var freed = 0
        var shrunk = 0
        var failedInARow = 0
        var stop: Stop?
        shrinking = .running(done: 0, of: pending.count, freed: 0)
        await BackgroundWork.run(title: "Making room") { report in
            for (index, video) in pending.enumerated() {
                if stopRequested { stop = .asked; break }
                if failedInARow >= 3 { stop = .failures; break }
                report(index, max(pending.count, 1), "\(index) of \(pending.count) videos, \(Self.size(freed)) freed")
                switch await shrink(video) {
                case .saved(let saved):
                    freed += saved
                    shrunk += 1
                    failedInARow = 0
                case .kept: failedInARow = 0
                case .failed: failedInARow += 1
                case .lowSpace: stop = .lowSpace
                }
                if stop == .lowSpace { break }
                shrinking = .running(done: index + 1, of: pending.count, freed: freed)
            }
        }
        shrinking = .finished(shrunk: shrunk, freed: freed, stopped: stop)
        if stop == nil { Haptics.landed() } else { Haptics.failed() }
        await measure()
        census = nil
        takeCensus()
    }

    func stop() { stopRequested = true }

    /// New videos, quietly, once a whole-journal run has been done. Called when the app
    /// becomes active; one pass at a time, and none while the phone is short of power or hot.
    func shrinkNewVideos() {
        guard shrinksNewVideos, autoTask == nil, !isWorking, !importCopiesInTheWay else { return }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        autoTask = Task { [weak self] in
            guard let self else { return }
            defer { autoTask = nil }
            for video in pendingVideos() {
                if Task.isCancelled || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { break }
                switch await shrink(video) {
                case .failed, .lowSpace: return
                case .saved, .kept: continue
                }
            }
        }
    }

    /// Re-saves one video and swaps it in if the copy passes.
    ///
    /// Only a settled answer is recorded: not worth trying, or tried and the copy wasn't good
    /// enough. An export that fails is left unrecorded, because the usual reason is passing
    /// (iOS pausing the encoder, a timeout), and it's tried again next time.
    private func shrink(_ video: Pending) async -> Outcome {
        let path = video.relativePath
        guard fileStore.ensureDownloaded(path), let originalBytes = fileStore.sizeBytes(of: path) else { return .failed }
        let source = fileStore.url(for: path)
        guard let original = await Self.facts(of: source, bytes: originalBytes) else { return .failed }
        guard VideoShrink.worthTrying(original) else {
            ledger.markChecked(path, bytes: originalBytes)
            return .kept
        }

        // The copy is written before the original goes, so there must be room for both.
        guard ShrinkSpace.enough(available: Self.availableSpace(), forOriginalOf: originalBytes) else {
            log.info("paused: not enough free space for \(path, privacy: .public)")
            return .lowSpace
        }

        let type: AVFileType = source.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("shrink-\(video.id.uuidString).\(type == .mov ? "mov" : "mp4")")
        try? FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }

        guard await Self.export(source, to: output, as: type, seconds: original.seconds),
              let bytes = (try? output.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              let copy = await Self.facts(of: output, bytes: bytes)
        else {
            log.info("export failed for \(path, privacy: .public); will try again")
            return .failed
        }
        guard VideoShrink.acceptable(original: original, copy: copy) else {
            // A good export that still wasn't good enough would come out the same next time.
            log.info("kept original \(path, privacy: .public)")
            ledger.markChecked(path, bytes: originalBytes)
            return .kept
        }
        // The file may have been replaced or deleted while this ran; only the bytes this
        // started from are swapped out.
        guard fileStore.sizeBytes(of: path) == originalBytes else { return .failed }
        do {
            let newBytes = try fileStore.replace(path, with: output)
            ledger.markChecked(path, bytes: newBytes)
            return .saved(originalBytes - newBytes)
        } catch {
            log.error("replace failed for \(path, privacy: .public): \(error.localizedDescription)")
            return .failed
        }
    }

    nonisolated private static func availableSpace() -> Int {
        let values = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Int(values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    // MARK: - Census

    /// Reads every video's size on screen and length, without changing any, so the Storage
    /// page can say what the room goes on. Once per launch, or after a shrink.
    func takeCensus() {
        guard census == nil, censusTask == nil else { return }
        let roots = mediaRoots
        censusTask = Task { [weak self] in
            let videos = await Task.detached(priority: .utility) {
                roots.flatMap { Self.files(in: $0) }.filter {
                    ["mov", "mp4", "m4v"].contains($0.0.pathExtension.lowercased())
                }
            }.value
            var census = VideoCensus()
            self?.censusRead = (0, videos.count)
            for (index, (url, bytes)) in videos.enumerated() {
                if Task.isCancelled { break }
                census.add(await Self.facts(of: url, bytes: bytes), bytes: bytes)
                if index % 20 == 0 { self?.censusRead = (index, videos.count) }
            }
            self?.census = census
            self?.censusRead = nil
            self?.censusTask = nil
        }
    }

    nonisolated private static func facts(of url: URL, bytes: Int) async -> VideoShrink.Facts? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite else { return nil }
        let videoTrack = try? await asset.loadTracks(withMediaType: .video).first
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var longest = 0
        var rate = 0
        if let videoTrack {
            let size = (try? await videoTrack.load(.naturalSize)) ?? .zero
            longest = Int(max(abs(size.width), abs(size.height)))
            rate = Int((try? await videoTrack.load(.estimatedDataRate)) ?? 0)
        }
        return VideoShrink.Facts(bytes: bytes, seconds: duration.seconds, longestSide: longest,
                                 bitrate: rate, hasVideo: videoTrack != nil, hasAudio: !audio.isEmpty)
    }

    /// 1080p HEVC through AVFoundation's own export, which keeps HDR, orientation, every
    /// audio track and the video's date and place, none of which a hand-built encode does.
    nonisolated private static func export(_ source: URL, to output: URL, as type: AVFileType, seconds: Double) async -> Bool {
        let asset = AVURLAsset(url: source)
        let preset = AVAssetExportPresetHEVC1920x1080
        guard await AVAssetExportSession.compatibility(ofExportPreset: preset, with: asset, outputFileType: type),
              let session = AVAssetExportSession(asset: asset, presetName: preset)
        else { return false }
        session.outputURL = output
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        session.metadata = await keptMetadata(of: asset)
        nonisolated(unsafe) let exporting = session
        // Encoding takes about as long as the video plays; well past that, it's stuck.
        let done: Bool = await withTimeLimit(seconds: max(300, seconds * 6), onTimeout: false) { finish in
            exporting.exportAsynchronously { finish(true) }
            return { exporting.cancelExport() }
        }
        return done && session.status == .completed
    }

    /// The video's own metadata, with its recording date made explicit.
    ///
    /// An export stamps the new file's header with the time of the export. Where the date
    /// lived only in the original's header, that would quietly turn a 2019 video into one
    /// from today, so the date is carried over as a metadata item of its own.
    nonisolated private static func keptMetadata(of asset: AVURLAsset) async -> [AVMetadataItem] {
        var items = (try? await asset.load(.metadata)) ?? []
        guard let date = try? await asset.load(.creationDate)?.load(.dateValue) else { return items }
        let dated = items.contains {
            $0.identifier == .quickTimeMetadataCreationDate || $0.identifier == .commonIdentifierCreationDate
        }
        guard !dated else { return items }
        let stamp = ISO8601DateFormatter().string(from: date) as NSString
        for identifier in [AVMetadataIdentifier.quickTimeMetadataCreationDate, .commonIdentifierCreationDate] {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = stamp
            items.append(item)
        }
        return items
    }

    // MARK: - Import copies

    /// Checks every photo and video in Documents against the journal and removes the ones it
    /// already has. Asked for, behind a confirmation.
    func removeImportCopies() async {
        guard !isWorking, let documents = Self.documents else { return }
        let roots = mediaRoots
        cleaning = .checking(done: 0, of: usage?.importCopyCount ?? 0)
        let progress = Progress()
        let watcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.cleaning = .checking(done: Int(progress.completedUnitCount), of: Int(progress.totalUnitCount))
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        var outcome: (files: Int, bytes: Int, kept: Int) = (0, 0, 0)
        await BackgroundWork.run(title: "Removing import copies") { report in
            outcome = await Task.detached(priority: .userInitiated) {
                let found = ImportCopies.find(in: documents, mediaRoots: roots) { done, total in
                    progress.totalUnitCount = Int64(total)
                    progress.completedUnitCount = Int64(done)
                }
                let removed = ImportCopies.remove(found, under: documents)
                return (removed.files, removed.bytes, found.unmatched)
            }.value
            report(1, 1, "Done")
        }
        watcher.cancel()
        cleaning = .finished(files: outcome.files, bytes: outcome.bytes, kept: outcome.kept)
        Haptics.landed()
        await measure()
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
