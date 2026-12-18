import Foundation
import Testing

@testable import CodenamePromiseCore

/// ADR-027. Every test here is about what must *not* be deleted or replaced: getting space
/// back is worth nothing if it costs one photo.
@Suite("Storage: import copies and smaller videos")
struct StorageTests {
    private let manager = FileManager.default

    private func makeDir() throws -> URL {
        let url = manager.temporaryDirectory.appendingPathComponent("storage-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func put(_ bytes: [UInt8], at url: URL) throws {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
    }

    // MARK: - Import copies

    @Test func removesOnlyFilesWithAnIdenticalCopyInTheJournal() throws {
        let documents = try makeDir(), media = try makeDir()
        let photo: [UInt8] = Array("a photo".utf8)
        try put(photo, at: documents.appendingPathComponent("2019/beach.jpg"))
        try put(photo, at: media.appendingPathComponent("media/abc/original.jpg"))
        // Same size, different bytes: not a copy, however alike it looks.
        try put(Array("b photo".utf8), at: documents.appendingPathComponent("2019/lookalike.jpg"))
        // Nothing like it in the journal.
        try put(Array("never imported".utf8), at: documents.appendingPathComponent("2019/new.mov"))
        // The entry's words stay, matched or not.
        try put(Array("a photo".utf8), at: documents.appendingPathComponent("2019/2019-06-01.md"))

        let found = ImportCopies.find(in: documents, mediaRoots: [media])
        #expect(found.removable.map(\.lastPathComponent) == ["beach.jpg"])
        #expect(found.unmatched == 2)

        let removed = ImportCopies.remove(found, under: documents)
        #expect(removed.files == 1)
        #expect(!manager.fileExists(atPath: documents.appendingPathComponent("2019/beach.jpg").path))
        #expect(manager.fileExists(atPath: documents.appendingPathComponent("2019/lookalike.jpg").path))
        #expect(manager.fileExists(atPath: documents.appendingPathComponent("2019/new.mov").path))
        #expect(manager.fileExists(atPath: documents.appendingPathComponent("2019/2019-06-01.md").path))
        // The journal's own copy is never touched.
        #expect(manager.fileExists(atPath: media.appendingPathComponent("media/abc/original.jpg").path))
    }

    @Test func foldersLeftEmptyGoButDocumentsStays() throws {
        let documents = try makeDir(), media = try makeDir()
        let bytes: [UInt8] = [1, 2, 3, 4]
        try put(bytes, at: documents.appendingPathComponent("2020/June/a.png"))
        try put(bytes, at: media.appendingPathComponent("media/x/original.png"))

        ImportCopies.remove(ImportCopies.find(in: documents, mediaRoots: [media]), under: documents)
        #expect(!manager.fileExists(atPath: documents.appendingPathComponent("2020").path))
        #expect(manager.fileExists(atPath: documents.path))
    }

    @Test func emptyFilesAreNeverCalledCopies() throws {
        let documents = try makeDir(), media = try makeDir()
        try put([], at: documents.appendingPathComponent("a.jpg"))
        try put([], at: media.appendingPathComponent("media/y/original.jpg"))
        #expect(ImportCopies.find(in: documents, mediaRoots: [media]).removable.isEmpty)
    }

    @Test func aCopyInAnOlderRootCounts() throws {
        let documents = try makeDir(), current = try makeDir(), previous = try makeDir()
        let bytes: [UInt8] = Array("old root".utf8)
        try put(bytes, at: documents.appendingPathComponent("v.mov"))
        try put(bytes, at: previous.appendingPathComponent("media/z/original.mov"))
        #expect(ImportCopies.find(in: documents, mediaRoots: [current, previous]).removable.count == 1)
    }

    @Test func theJournalsOwnStoreIsNeverACandidateEvenUnderDocuments() throws {
        let documents = try makeDir()
        let media = documents.appendingPathComponent("Media", isDirectory: true)
        try put(Array("only copy".utf8), at: media.appendingPathComponent("media/q/original.jpg"))
        let found = ImportCopies.find(in: documents, mediaRoots: [media])
        #expect(found.removable.isEmpty)
        #expect(found.unmatched == 0)
    }

    // MARK: - Replacing a video

    @Test func replaceKeepsThePathAndSwapsTheBytes() throws {
        let root = try makeDir()
        let store = MediaFileStore(root: root)
        let original = try store.write(Data(repeating: 7, count: 100), extension: "mov")
        let smaller = try makeDir().appendingPathComponent("small.mov")
        try Data(repeating: 9, count: 40).write(to: smaller)

        let size = try store.replace(original.relativePath, with: smaller)
        #expect(size == 40)
        #expect(try Data(contentsOf: store.url(for: original.relativePath)) == Data(repeating: 9, count: 40))
        #expect(!manager.fileExists(atPath: smaller.path))
    }

    @Test func replacingAMissingFileThrowsAndCreatesNothing() throws {
        let store = MediaFileStore(root: try makeDir())
        let smaller = try makeDir().appendingPathComponent("small.mov")
        try Data([1]).write(to: smaller)
        #expect(throws: (any Error).self) { try store.replace("media/gone/original.mov", with: smaller) }
        #expect(!store.exists("media/gone/original.mov"))
    }

    // MARK: - Deciding

    private let fourK = VideoShrink.Facts(bytes: 300_000_000, seconds: 60, longestSide: 3840, bitrate: 40_000_000, hasAudio: true)

    @Test func tries4KAndHeavyVideosButNotEfficientOrSmallOnes() {
        #expect(VideoShrink.worthTrying(fourK))
        let heavy1080 = VideoShrink.Facts(bytes: 150_000_000, seconds: 60, longestSide: 1920, bitrate: 20_000_000, hasAudio: true)
        #expect(VideoShrink.worthTrying(heavy1080))
        let efficient = VideoShrink.Facts(bytes: 60_000_000, seconds: 60, longestSide: 1920, bitrate: 5_500_000, hasAudio: true)
        #expect(!VideoShrink.worthTrying(efficient))
        let tiny = VideoShrink.Facts(bytes: 3_000_000, seconds: 2, longestSide: 3840, bitrate: 12_000_000, hasAudio: true)
        #expect(!VideoShrink.worthTrying(tiny))
    }

    @Test func aCopyReplacesTheOriginalOnlyWhenItIsWhole() {
        var copy = VideoShrink.Facts(bytes: 60_000_000, seconds: 60.1, longestSide: 1920, bitrate: 8_000_000, hasAudio: true)
        #expect(VideoShrink.acceptable(original: fourK, copy: copy))

        var short = copy; short.seconds = 30
        #expect(!VideoShrink.acceptable(original: fourK, copy: short))

        var silent = copy; silent.hasAudio = false
        #expect(!VideoShrink.acceptable(original: fourK, copy: silent))

        var noPicture = copy; noPicture.hasVideo = false
        #expect(!VideoShrink.acceptable(original: fourK, copy: noPicture))

        copy.bytes = 280_000_000  // barely smaller: not worth a second encode
        #expect(!VideoShrink.acceptable(original: fourK, copy: copy))
    }

    @Test func theLedgerSkipsAVideoOnlyAtTheSizeItWasCheckedAt() {
        let ledger = VideoShrinkLedger(defaults: UserDefaults(suiteName: "ledger-\(UUID())")!)
        ledger.markChecked("media/a/original.mov", bytes: 60)
        #expect(ledger.isChecked("media/a/original.mov", bytes: 60))
        #expect(!ledger.isChecked("media/a/original.mov", bytes: 300))
        #expect(!ledger.isChecked("media/b/original.mov", bytes: 60))
    }
}

@Suite("Video census")
struct VideoCensusTests {
    @Test func groupsBySizeOnScreen() {
        var census = VideoCensus()
        census.add(.init(bytes: 400_000_000, seconds: 60, longestSide: 3840, bitrate: 50_000_000, hasAudio: true), bytes: 400_000_000)
        census.add(.init(bytes: 60_000_000, seconds: 60, longestSide: 1920, bitrate: 8_000_000, hasAudio: true), bytes: 60_000_000)
        census.add(.init(bytes: 10_000_000, seconds: 30, longestSide: 1280, bitrate: 2_500_000, hasAudio: true), bytes: 10_000_000)
        census.add(nil, bytes: 5_000_000)
        #expect(census.larger == .init(count: 1, bytes: 400_000_000))
        #expect(census.fullHD == .init(count: 1, bytes: 60_000_000))
        #expect(census.smaller == .init(count: 1, bytes: 10_000_000))
        #expect(census.unreadable == .init(count: 1, bytes: 5_000_000))
        #expect(census.count == 4)
        #expect(census.seconds == 150)
    }

    @Test func theTargetEstimateNeverGrowsAVideo() {
        var census = VideoCensus()
        // Already smaller than the target would make it: counted as it is.
        census.add(.init(bytes: 1_000_000, seconds: 10, longestSide: 1280, bitrate: 800_000, hasAudio: true), bytes: 1_000_000)
        census.add(.init(bytes: 60_000_000, seconds: 60, longestSide: 1920, bitrate: 8_000_000, hasAudio: true), bytes: 60_000_000)
        #expect(census.bytesAtTarget == 1_000_000 + 60 * VideoCensus.bytesPerSecondAtTarget)
    }

    @Test func averageBitrateIgnoresUnreadable() {
        var census = VideoCensus()
        census.add(.init(bytes: 10_000_000, seconds: 10, longestSide: 1920, bitrate: 8_000_000, hasAudio: true), bytes: 10_000_000)
        census.add(nil, bytes: 999_000_000)
        #expect(census.averageBitrate == 8_000_000)
    }

    @Test func shrinkNeedsRoomForTheCopyAndAMargin() {
        #expect(!ShrinkSpace.enough(available: 2_400_000_000, forOriginalOf: 500_000_000))
        #expect(ShrinkSpace.enough(available: 2_500_000_000, forOriginalOf: 500_000_000))
    }
}

@Suite("Video shrink at 5 Mbps")
struct VideoShrinkTargetTests {
    @Test func aTypical1080pVideoIsNowWorthTrying() {
        // What most of a real journal is: 1080p HEVC at about 8 Mbps.
        let typical = VideoShrink.Facts(bytes: 68_000_000, seconds: 68, longestSide: 1920, bitrate: 7_900_000, hasAudio: true)
        #expect(VideoShrink.worthTrying(typical))
    }

    @Test func oneAlreadyNearTheTargetIsLeftAlone() {
        let near = VideoShrink.Facts(bytes: 60_000_000, seconds: 80, longestSide: 1920, bitrate: 6_000_000, hasAudio: true)
        #expect(!VideoShrink.worthTrying(near))
    }

    @Test func outputKeepsTheShapeAndNeverUpscales() {
        #expect(VideoShrink.outputSize(width: 3840, height: 2160) == (1920, 1080))
        #expect(VideoShrink.outputSize(width: 1080, height: 1920) == (1080, 1920))
        #expect(VideoShrink.outputSize(width: 1284, height: 2778) == (886, 1920))
        #expect(VideoShrink.outputSize(width: 640, height: 480) == (640, 480))
        let odd = VideoShrink.outputSize(width: 1001, height: 703)
        #expect(odd.width % 2 == 0 && odd.height % 2 == 0)
    }

    @Test func theNewLedgerStartsEmptySoEveryVideoIsLookedAtAgain() {
        let defaults = UserDefaults(suiteName: "ledger-v2-\(UUID())")!
        defaults.set(["media/a/original.mov": 10], forKey: "storage.videosChecked")
        let ledger = VideoShrinkLedger(defaults: defaults)
        #expect(!ledger.isChecked("media/a/original.mov", bytes: 10))
    }
}
