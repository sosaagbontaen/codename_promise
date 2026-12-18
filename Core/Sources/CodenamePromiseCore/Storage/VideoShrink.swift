import Foundation

/// When a video is worth re-saving smaller, and when the smaller one may take its place.
///
/// Videos were kept exactly as the camera wrote them, and a phone's camera writes 4K at
/// 40-60 Mbps: 1,259 videos came to 63 GB, most of what the app took. ADR-027 changes that
/// to HEVC at no more than 1080p and about 5 Mbps. Most of a journal is already 1080p at
/// around 8 Mbps, which Apple's 1080p export preset doesn't shrink (it made one 69 MB video
/// 75 MB), so the bitrate is set directly. These are the decisions around the encoder, here
/// so they can be tested without one.
public enum VideoShrink {
    /// What's known about a video before or after re-saving it.
    public struct Facts: Sendable, Equatable {
        public var bytes: Int
        public var seconds: Double
        /// The longer of width and height, in pixels.
        public var longestSide: Int
        /// The video track's bits per second.
        public var bitrate: Int
        public var hasVideo: Bool
        public var hasAudio: Bool

        public init(bytes: Int, seconds: Double, longestSide: Int, bitrate: Int, hasVideo: Bool = true, hasAudio: Bool) {
            self.bytes = bytes
            self.seconds = seconds
            self.longestSide = longestSide
            self.bitrate = bitrate
            self.hasVideo = hasVideo
            self.hasAudio = hasAudio
        }
    }

    /// The size it re-saves to, on its longer side.
    public static let longestSide = 1920
    /// The video bitrate it re-saves at. Side by side with the 8 Mbps original, faces and
    /// fabric looked the same at normal size; 720p was visibly softer (ADR-027).
    public static let targetBitrate = 5_000_000
    /// A video already near the target gains too little for the quality a second encode costs.
    public static let worthTryingAbove = 6_500_000
    /// Small files aren't worth the battery.
    public static let smallestWorthTrying = 8_000_000
    /// The smaller copy must be at most this share of the original, or the original stays.
    public static let mustShrinkTo = 0.8

    /// Whether to try at all.
    public static func worthTrying(_ video: Facts) -> Bool {
        guard video.hasVideo, video.seconds > 0, video.bytes >= smallestWorthTrying else { return false }
        return video.longestSide > longestSide || video.bitrate > worthTryingAbove
    }

    /// The size to encode at: the same shape, the longer side at most 1920, never larger than
    /// it was, and even on both sides, which the encoder needs.
    public static func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longer = max(width, height)
        guard longer > 0 else { return (0, 0) }
        let scale = min(1, Double(longestSide) / Double(longer))
        func even(_ value: Int) -> Int { max(2, Int((Double(value) * scale).rounded()) & ~1) }
        return (even(width), even(height))
    }

    /// Whether the re-saved copy may replace the original: it plays, it's the same length,
    /// it kept its sound, and it's meaningfully smaller. Anything less and the original stays.
    public static func acceptable(original: Facts, copy: Facts) -> Bool {
        guard copy.hasVideo, copy.bytes > 0, copy.seconds > 0 else { return false }
        if original.hasAudio && !copy.hasAudio { return false }
        let tolerance = max(0.5, original.seconds * 0.01)
        guard abs(copy.seconds - original.seconds) <= tolerance else { return false }
        return Double(copy.bytes) <= Double(original.bytes) * mustShrinkTo
    }
}

/// Which videos have already been looked at, so each is re-saved at most once.
///
/// Keyed by path and size: a video re-saved is recorded at its new size and skipped from
/// then on, and one that wasn't worth it is skipped too. A file that changes size for any
/// other reason gets looked at again, which costs a little time and nothing else.
///
/// Outside the journal, like `InboxHistory`: losing it loses no one's writing, only the
/// record of which videos were checked, and checking one again finds nothing to do.
public final class VideoShrinkLedger: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    /// `.v2` since the target moved to 5 Mbps: videos settled under the 1080p-preset rule are
    /// looked at again under the new one.
    public init(defaults: UserDefaults = .standard, key: String = "storage.videosChecked.v2") {
        self.defaults = defaults
        self.key = key
    }

    public func isChecked(_ relativePath: String, bytes: Int) -> Bool {
        lock.withLock { stored[relativePath] == bytes }
    }

    public func markChecked(_ relativePath: String, bytes: Int) {
        lock.withLock {
            var all = stored
            all[relativePath] = bytes
            defaults.set(all, forKey: key)
        }
    }

    private var stored: [String: Int] {
        (defaults.dictionary(forKey: key) as? [String: Int]) ?? [:]
    }
}

/// What a journal's videos are, grouped by size on screen, so the room they take can be
/// explained rather than guessed at. Read-only: it changes no video.
public struct VideoCensus: Sendable, Equatable {
    public struct Group: Sendable, Equatable {
        public var count = 0
        public var bytes = 0
        public init(count: Int = 0, bytes: Int = 0) {
            self.count = count
            self.bytes = bytes
        }
    }

    /// Longer side over 1920: 4K and the like. These are what the 1080p shrink is for.
    public var larger = Group()
    /// 1080p: what iPhone records by default, and what the shrink saves to.
    public var fullHD = Group()
    /// Smaller than 1080p.
    public var smaller = Group()
    /// Couldn't be read: not downloaded yet, or damaged.
    public var unreadable = Group()
    /// Total length of the videos that could be read.
    public var seconds: Double = 0
    /// What the readable ones would take at the shrink's bitrate, never more than now.
    public var bytesAtTarget = 0

    /// What a re-saved video with its sound comes to, in bytes per second.
    public static let bytesPerSecondAtTarget = (VideoShrink.targetBitrate + 128_000) / 8

    public init() {}

    public var count: Int { larger.count + fullHD.count + smaller.count + unreadable.count }
    public var readableBytes: Int { larger.bytes + fullHD.bytes + smaller.bytes }

    /// Average bits per second across the readable videos.
    public var averageBitrate: Int {
        seconds > 0 ? Int(Double(readableBytes) * 8 / seconds) : 0
    }

    public mutating func add(_ video: VideoShrink.Facts?, bytes: Int) {
        guard let video, video.hasVideo, video.seconds > 0 else {
            unreadable.count += 1
            unreadable.bytes += bytes
            return
        }
        switch video.longestSide {
        case (VideoShrink.longestSide + 1)...: larger.count += 1; larger.bytes += video.bytes
        case 1800...VideoShrink.longestSide: fullHD.count += 1; fullHD.bytes += video.bytes
        default: smaller.count += 1; smaller.bytes += video.bytes
        }
        seconds += video.seconds
        bytesAtTarget += min(video.bytes, Int(video.seconds * Double(Self.bytesPerSecondAtTarget)))
    }
}

/// Whether there's room to write a re-saved copy before the original is let go.
public enum ShrinkSpace {
    /// Kept free beyond the copy itself, so a shrink never fills the phone.
    public static let margin = 2_000_000_000

    /// The copy is never larger than the original, so the original's size bounds it.
    public static func enough(available: Int, forOriginalOf bytes: Int) -> Bool {
        available >= bytes + margin
    }
}
