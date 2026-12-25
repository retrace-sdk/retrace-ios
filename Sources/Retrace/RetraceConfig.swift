import Foundation

/// Visual redaction style applied inside native Rust memory before pixels touch disk.
public enum MaskStyle: UInt8, Sendable, Equatable {
    /// Dark slate block with subtle diagonal stripes.
    case solid = 0
    /// 8x8 mosaic pixelation over the masked region.
    case pixelate = 1
}

/// Output container format when exporting a replay.
public enum ExportFormat: UInt8, Sendable, Equatable {
    /// Lossless dirty-subrect Animated WebP (smallest for crisp UI).
    case webp = 0
    /// Standard faststart H.264/AVC1 MP4 (universal playback in Slack, Jira, Safari, QuickTime).
    case mp4 = 1

    public var fileExtension: String {
        switch self {
        case .webp: return "webp"
        case .mp4: return "mp4"
        }
    }
}

/// Pixel byte layout accepted by ``RetraceEngine/pushFrame``.
public enum PixelFormat: UInt8, Sendable, Equatable {
    case rgba8888 = 0
    case bgra8888 = 1
}

/// Type of user touch interaction.
public enum TouchKind: UInt8, Sendable, Equatable {
    case down = 1
    case move = 2
    case up = 3
}

/// Normalized `[0.0, 1.0]` rectangle specifying a PII region to redact.
public struct MaskRect: Sendable, Equatable {
    public var x: Float
    public var y: Float
    public var width: Float
    public var height: Float

    public init(x: Float, y: Float, width: Float, height: Float) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Configuration for ``Retrace/install(config:)``.
public struct RetraceConfig: Sendable, Equatable {
    /// Baseline capture rate when user is idle (default: 2 FPS).
    public var idleFps: Int
    /// Boosted capture rate immediately after user touch/scroll (default: 10 FPS).
    public var activeFps: Int
    /// How long (ms) to stay in ``activeFps`` after the last touch event (default: 1500 ms).
    public var boostDurationMs: UInt64
    /// Maximum output width in pixels (aspect ratio preserved; rounded to even).
    public var maxWidth: UInt32
    /// Maximum output height in pixels (aspect ratio preserved; rounded to even).
    public var maxHeight: UInt32
    /// Size in bytes of each of the 2 rotating mmap segments (total disk budget = 2x).
    public var segmentSizeBytes: UInt64
    /// Minimum interval between periodic keyframes in milliseconds.
    public var keyframeIntervalMs: UInt64
    /// How sensitive PII regions are redacted.
    public var maskStyle: MaskStyle
    /// Extra safety padding (points) around masked bounds to prevent edge bleed during scroll.
    public var maskPaddingPt: Double
    /// Automatically redact secure text fields (`isSecureTextEntry`, passwords, credit cards, emails).
    public var maskPasswordsAutomatically: Bool
    /// Optional Strict Privacy Mode (GDPR / Fintech / Healthcare): when `true`, automatically
    /// redacts all `UILabel`, `UITextField`, `UITextView`, and web views unless explicitly
    /// whitelisted with `UIView.retraceUnmasked = true` or SwiftUI `.retraceUnmask()`.
    public var maskAllText: Bool
    /// Record touch coordinates so exported replays show user tap ripples.
    public var recordTouches: Bool
    /// Install an `NSSetUncaughtExceptionHandler` hook that marks pending crash replays and flushes mmap.
    public var installCrashHandler: Bool
    /// Output format automatically exported for `onCrashReplay` in ``Retrace/install(config:onCrashReplay:)`` (default: `.mp4`).
    public var crashReplayFormat: ExportFormat
    /// Maximum duration (ms) automatically exported for `onCrashReplay` (default: 30,000 ms).
    public var crashReplayMaxDurationMs: UInt64
    /// Optional custom storage directory (defaults to `Application Support/retrace_ring`).
    public var storageDirectory: URL?

    public init(
        idleFps: Int = 2,
        activeFps: Int = 10,
        boostDurationMs: UInt64 = 1_500,
        maxWidth: UInt32 = 360,
        maxHeight: UInt32 = 800,
        segmentSizeBytes: UInt64 = 4 * 1024 * 1024,
        keyframeIntervalMs: UInt64 = 5_000,
        maskStyle: MaskStyle = .solid,
        maskPaddingPt: Double = 4.0,
        maskPasswordsAutomatically: Bool = true,
        maskAllText: Bool = false,
        recordTouches: Bool = true,
        installCrashHandler: Bool = true,
        crashReplayFormat: ExportFormat = .mp4,
        crashReplayMaxDurationMs: UInt64 = 30_000,
        storageDirectory: URL? = nil
    ) {
        self.idleFps = idleFps
        self.activeFps = activeFps
        self.boostDurationMs = boostDurationMs
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.segmentSizeBytes = segmentSizeBytes
        self.keyframeIntervalMs = keyframeIntervalMs
        self.maskStyle = maskStyle
        self.maskPaddingPt = maskPaddingPt
        self.maskPasswordsAutomatically = maskPasswordsAutomatically
        self.maskAllText = maskAllText
        self.recordTouches = recordTouches
        self.installCrashHandler = installCrashHandler
        self.crashReplayFormat = crashReplayFormat
        self.crashReplayMaxDurationMs = crashReplayMaxDurationMs
        self.storageDirectory = storageDirectory
    }
}

/// Record kind emitted by the Rust engine for a captured frame.
public enum FrameKind: UInt8, Sendable, Equatable {
    case keyframe = 1
    case delta = 2
    case skipped = 4

    init(code: UInt8) {
        self = FrameKind(rawValue: code) ?? .skipped
    }
}

/// Real-time telemetry emitted by Rust after each captured frame.
public struct FrameMetrics: Sendable, Equatable {
    public let seq: UInt64
    public let kind: FrameKind
    public let dirtyTiles: UInt32
    public let totalTiles: UInt32
    public let compressedBytes: UInt64
    public let elapsedUs: UInt64
    public let currentTargetFps: Int
    public let isBoosted: Bool
    public let skippedRender: Bool

    public init(
        seq: UInt64,
        kind: FrameKind,
        dirtyTiles: UInt32,
        totalTiles: UInt32,
        compressedBytes: UInt64,
        elapsedUs: UInt64,
        currentTargetFps: Int,
        isBoosted: Bool,
        skippedRender: Bool = false
    ) {
        self.seq = seq
        self.kind = kind
        self.dirtyTiles = dirtyTiles
        self.totalTiles = totalTiles
        self.compressedBytes = compressedBytes
        self.elapsedUs = elapsedUs
        self.currentTargetFps = currentTargetFps
        self.isBoosted = isBoosted
        self.skippedRender = skippedRender
    }
}

/// Statistics returned by ``Retrace/exportReplay`` / ``RetraceEngine/export``.
public struct ExportResult: Sendable, Equatable {
    public let fileURL: URL
    public let format: ExportFormat
    public let frameCount: UInt64
    public let touchCount: UInt64
    public let durationMs: UInt64
    public let width: UInt32
    public let height: UInt32
    public let outputBytes: UInt64
    public let recoveredSegments: UInt64
    public let skippedCorruptTail: Bool
    public let encodeElapsedMs: UInt64
}

/// Summary returned by ``Retrace/inspect`` / ``RetraceEngine/inspect``.
public struct InspectionResult: Sendable, Equatable {
    public let segmentCount: UInt64
    public let totalRecords: UInt64
    public let keyframeCount: UInt64
    public let deltaCount: UInt64
    public let skipCount: UInt64
    public let touchCount: UInt64
    public let durationMs: UInt64
    public let skippedCorruptTail: Bool
}

/// Errors thrown by the Retrace native engine.
public enum RetraceError: Error, LocalizedError, Sendable, Equatable {
    case notInstalled
    case emptyReplay
    case invalidArgument(String)
    case nativeFailure(code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "Retrace is not installed. Call Retrace.install() first."
        case .emptyReplay:
            return "Replay buffer contains no decodable frames."
        case .invalidArgument(let msg):
            return "Invalid argument: \(msg)"
        case .nativeFailure(let code, let msg):
            return "Retrace native error (\(code)): \(msg)"
        }
    }
}
