import AVFoundation
import CodenamePromiseCore
import Foundation
import Observation
import OSLog
import SwiftData
import UIKit
import VideoToolbox

private let log = Logger(subsystem: "com.codenamepromise.journal", category: "storage")

/// How much room the journal takes, and the two ways to give some back (ADR-027).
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
    /// nothing: the two share their bytes, so the new copy only adds to them (ADR-027).
    ///
    /// Files a cleanup found no copy of share nothing with the journal, so they don't count;
    /// nor does a scrap under 50 MB, which can't matter either way.
    var importCopiesInTheWay: Bool {
        let unmatched = UserDefaults.standard.integer(forKey: Self.unmatchedKey)
        return (usage?.importCopies ?? 0) > unmatched + 50_000_000
    }
    nonisolated private static let unmatchedKey = "storage.importUnmatchedBytes"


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
        // Shown at once and claimed at once: a second tap while this gets ready can't start a
        // second run over the same files.
        guard !isWorking else { return }
        shrinking = .running(done: 0, of: 0, freed: 0)
        autoTask?.cancel()
        await autoTask?.value
        await measure()
        guard !importCopiesInTheWay else {
            shrinking = .idle
            return
        }
        Self.sweepLeftovers()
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

    /// The automatic pass runs only while the app is open. In the background iOS can stop
    /// feeding the encoder, which stalled a pass that a tapped Shrink then waited on.
    func leftApp() {
        autoTask?.cancel()
    }

    /// New videos, quietly, once a whole-journal run has been done. Called when the app
    /// becomes active; one pass at a time, and none while the phone is short of power or hot.
    func shrinkNewVideos() {
        guard shrinksNewVideos, autoTask == nil, !isWorking, !importCopiesInTheWay else { return }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        autoTask = Task { [weak self] in
            guard let self else { return }
            defer { autoTask = nil }
            Self.sweepLeftovers()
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

    /// Copies a run never finished, from a crash or a stalled encode, so they can't pile up.
    nonisolated private static func sweepLeftovers() {
        let tmp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
        for name in names where name.hasPrefix("shrink-") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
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

    /// HEVC at no more than 1080p and `VideoShrink.targetBitrate`, read and written frame by
    /// frame. Apple's export presets choose their own bitrate and leave a typical 1080p video
    /// larger than it was, so the encoder is set directly (ADR-027).
    ///
    /// Sound is copied as it is, without re-encoding. Orientation, the recording date and
    /// place come across, and HDR (HLG or PQ) stays HDR in 10-bit.
    nonisolated private static func export(_ source: URL, to output: URL, as type: AVFileType, seconds: Double) async -> Bool {
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await videoTrack.load(.naturalSize),
              let transform = try? await videoTrack.load(.preferredTransform),
              let format = try? await videoTrack.load(.formatDescriptions).first
        else { return false }
        let frameRate = (try? await videoTrack.load(.nominalFrameRate)) ?? 30
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var audioFormats: [CMFormatDescription?] = []
        for track in audioTracks {
            audioFormats.append(try? await track.load(.formatDescriptions).first)
        }
        let metadata = await keptMetadata(of: asset)

        let size = VideoShrink.outputSize(width: Int(abs(natural.width)), height: Int(abs(natural.height)))
        let color = colorProperties(of: format)
        let hdr = [kCVImageBufferTransferFunction_ITU_R_2100_HLG as String,
                   kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String]
            .contains(color[AVVideoTransferFunctionKey] ?? "")

        let job: ShrinkJob
        do {
            let reader = try AVAssetReader(asset: asset)
            let writer = try AVAssetWriter(outputURL: output, fileType: type)
            writer.metadata = metadata
            // Not optimized for streaming: the file is played from the phone, and the extra
            // pass that rearranges it stalled finishing on the simulator, leaving a full-size
            // temporary copy behind each time.

            let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: hdr
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            videoOut.alwaysCopiesSampleData = false
            let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: size.width,
                AVVideoHeightKey: size.height,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoColorPropertiesKey: color,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: VideoShrink.targetBitrate,
                    AVVideoExpectedSourceFrameRateKey: Int(frameRate.rounded()),
                    AVVideoProfileLevelKey: hdr
                        ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
                        : kVTProfileLevel_HEVC_Main_AutoLevel as String,
                ] as [String: Any],
            ])
            videoIn.transform = transform
            videoIn.expectsMediaDataInRealTime = false
            guard reader.canAdd(videoOut), writer.canAdd(videoIn) else { return false }
            reader.add(videoOut)
            writer.add(videoIn)
            var pairs = [(videoOut as AVAssetReaderOutput, videoIn)]

            for (track, hint) in zip(audioTracks, audioFormats) {
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
                input.expectsMediaDataInRealTime = false
                // A sound track that can't be carried over makes the copy fail the check
                // (it must keep its sound), so the original stays.
                guard reader.canAdd(out), writer.canAdd(input) else { return false }
                reader.add(out)
                writer.add(input)
                pairs.append((out, input))
            }
            job = ShrinkJob(reader: reader, writer: writer, pairs: pairs)
        } catch {
            return false
        }

        // Encoding runs at a few times playback speed; well past that, it's stuck. Stop, or the
        // automatic pass being cancelled, ends it too rather than leaving it to the time limit.
        return await withTaskCancellationHandler {
            await withTimeLimit(seconds: max(300, seconds * 6), onTimeout: false) { finish in
                job.run(finish)
                return { job.cancel() }
            }
        } onCancel: {
            job.cancel()
        }
    }

    /// The source's colour, so the copy is tagged the same way. Rec. 709 where it isn't said.
    nonisolated private static func colorProperties(of format: CMFormatDescription) -> [String: String] {
        func value(_ key: CFString, _ fallback: CFString) -> String {
            (CMFormatDescriptionGetExtension(format, extensionKey: key) as? String) ?? fallback as String
        }
        return [
            AVVideoColorPrimariesKey: value(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            AVVideoTransferFunctionKey: value(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            AVVideoYCbCrMatrixKey: value(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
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
                UserDefaults.standard.set(found.unmatchedBytes, forKey: StorageCoordinator.unmatchedKey)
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

/// One re-save in flight: every track pumped from reader to writer on its own queue, and the
/// file finished once they all are. Reader and writer aren't Sendable; they're only touched
/// from here, one track per queue, which is how AVFoundation expects them used.
private final class ShrinkJob: @unchecked Sendable {
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let pairs: [(AVAssetReaderOutput, AVAssetWriterInput)]

    init(reader: AVAssetReader, writer: AVAssetWriter, pairs: [(AVAssetReaderOutput, AVAssetWriterInput)]) {
        self.reader = reader
        self.writer = writer
        self.pairs = pairs
    }

    private let lock = NSLock()
    private var finish: (@Sendable (Bool) -> Void)?
    /// Samples written so far, which the watchdog reads to tell a slow encode from a stuck one.
    private var written = 0
    private var watchdog: DispatchSourceTimer?

    private func wrote() {
        lock.lock()
        written += 1
        lock.unlock()
    }

    /// Ends the job if no sample has gone in for a minute. In the background iOS can stop
    /// feeding the encoder without failing it, and the writer then simply never asks again.
    private func watch() {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        var seen = -1
        var stillFor = 0
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            lock.lock()
            let now = written
            lock.unlock()
            if now == seen { stillFor += 15 } else { stillFor = 0; seen = now }
            if stillFor >= 60 {
                log.info("re-save made no progress for a minute; stopping it")
                cancel()
            }
        }
        watchdog = timer
        timer.resume()
    }

    /// Calls the finish handler once, from whichever of completion and cancellation is first.
    private func end(_ success: Bool) {
        lock.lock()
        let finish = self.finish
        self.finish = nil
        let watchdog = self.watchdog
        self.watchdog = nil
        lock.unlock()
        watchdog?.cancel()
        finish?(success)
    }

    func run(_ finish: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        self.finish = finish
        lock.unlock()
        let finish: @Sendable (Bool) -> Void = { [self] in end($0) }
        guard writer.startWriting(), reader.startReading() else {
            reader.cancelReading()
            writer.cancelWriting()
            finish(false)
            return
        }
        writer.startSession(atSourceTime: .zero)
        watch()
        let group = DispatchGroup()
        for (index, (output, input)) in pairs.enumerated() {
            group.enter()
            let queue = DispatchQueue(label: "shrink.track.\(index)")
            var done = false
            input.requestMediaDataWhenReady(on: queue) {
                guard !done else { return }
                while input.isReadyForMoreMediaData {
                    if let sample = output.copyNextSampleBuffer(), input.append(sample) {
                        self.wrote()
                        continue
                    }
                    // Out of samples, or the writer refused one: either way this track is done.
                    done = true
                    input.markAsFinished()
                    group.leave()
                    return
                }
            }
        }
        group.notify(queue: .global()) { [self] in
            guard reader.status == .completed, writer.status == .writing else {
                reader.cancelReading()
                writer.cancelWriting()
                finish(false)
                return
            }
            writer.finishWriting { [self] in finish(writer.status == .completed) }
        }
    }

    /// Ends the job now. A stalled writer never asks for more data, so the tracks would never
    /// report finishing; the caller is told at once instead of at the time limit.
    func cancel() {
        reader.cancelReading()
        writer.cancelWriting()
        end(false)
    }
}
