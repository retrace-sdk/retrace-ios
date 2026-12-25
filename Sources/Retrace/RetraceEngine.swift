import CRetraceFFI
import Foundation

/// Safe, thread-safe Swift wrapper around the Rust `retrace-ffi` C-ABI engine.
/// Works identically on iOS and macOS (enabling native `swift test` without a simulator).
public final class RetraceEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    public let storageDirectory: URL

    /// Opens or initializes a rotating mmap flight recorder in `storageDirectory`.
    public init(
        storageDirectory: URL,
        maxWidth: UInt32 = 360,
        maxHeight: UInt32 = 800,
        segmentSizeBytes: UInt64 = 4 * 1024 * 1024,
        keyframeIntervalMs: UInt64 = 5_000,
        maskStyle: MaskStyle = .solid
    ) throws {
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
        var dirURL = storageDirectory
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dirURL.setResourceValues(resourceValues)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: storageDirectory.path
        )
        #endif

        let raw: OpaquePointer? = storageDirectory.path.withCString { cPath in
            retrace_open(
                cPath,
                maxWidth,
                maxHeight,
                segmentSizeBytes,
                keyframeIntervalMs,
                maskStyle.rawValue
            )
        }
        guard let raw else {
            throw Self.makeError(code: Int32(RETRACE_ERR_RUNTIME))
        }
        self.handle = raw
        self.storageDirectory = storageDirectory
    }

    deinit {
        close()
    }

    /// Closes the underlying Rust recorder handle and frees native resources.
    public func close() {
        lock.lock()
        let h = handle
        handle = nil
        lock.unlock()
        if let h {
            retrace_close(h)
        }
    }

    /// Ingests an RGBA8888 or BGRA8888 pixel buffer with zero intermediate copies.
    @discardableResult
    public func pushFrame(
        pixels: UnsafeBufferPointer<UInt8>,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        pixelFormat: PixelFormat = .bgra8888,
        timestampMs: UInt64,
        masks: [MaskRect] = []
    ) throws -> FrameMetrics {
        let cMasks = masks.map {
            RetraceMaskRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
        }
        return try pushFrameRaw(
            pixels: pixels,
            width: width,
            height: height,
            stride: stride,
            pixelFormat: pixelFormat,
            timestampMs: timestampMs,
            cMasks: cMasks,
            currentTargetFps: 2,
            isBoosted: false
        )
    }

    /// Zero-allocation internal fast path used by ``RetraceCapturer`` with a reused `[RetraceMaskRect]`.
    internal func pushFrameRaw(
        pixels: UnsafeBufferPointer<UInt8>,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        pixelFormat: PixelFormat,
        timestampMs: UInt64,
        cMasks: [RetraceMaskRect],
        currentTargetFps: Int,
        isBoosted: Bool
    ) throws -> FrameMetrics {
        guard let base = pixels.baseAddress else {
            throw RetraceError.invalidArgument("Empty pixel buffer")
        }
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw RetraceError.notInstalled
        }

        var stats = RetraceIngestStats()
        let rc: Int32 = cMasks.withUnsafeBufferPointer { maskBuf in
            retrace_push_frame(
                h,
                base,
                pixels.count,
                width,
                height,
                stride,
                pixelFormat.rawValue,
                timestampMs,
                maskBuf.baseAddress,
                maskBuf.count,
                &stats
            )
        }
        try Self.check(rc)
        return FrameMetrics(
            seq: stats.seq,
            kind: FrameKind(code: stats.kind),
            dirtyTiles: stats.dirty_tiles,
            totalTiles: stats.total_tiles,
            compressedBytes: stats.compressed_bytes,
            elapsedUs: stats.elapsed_us,
            currentTargetFps: currentTargetFps,
            isBoosted: isBoosted,
            skippedRender: false
        )
    }

    /// Records a 0-GPU / 0-CPU heartbeat when the UI has not changed.
    @discardableResult
    public func pushHeartbeat(
        timestampMs: UInt64,
        currentTargetFps: Int = 2,
        isBoosted: Bool = false
    ) throws -> FrameMetrics {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw RetraceError.notInstalled
        }
        var stats = RetraceIngestStats()
        let rc = retrace_push_heartbeat(h, timestampMs, &stats)
        try Self.check(rc)
        return FrameMetrics(
            seq: stats.seq,
            kind: FrameKind(code: stats.kind),
            dirtyTiles: stats.dirty_tiles,
            totalTiles: stats.total_tiles,
            compressedBytes: stats.compressed_bytes,
            elapsedUs: stats.elapsed_us,
            currentTargetFps: currentTargetFps,
            isBoosted: isBoosted,
            skippedRender: true
        )
    }

    /// Records a normalized `[0.0, 1.0]` touch point directly into the mmap ring buffer.
    @discardableResult
    public func pushTouch(
        x: Float,
        y: Float,
        timestampMs: UInt64,
        kind: TouchKind
    ) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw RetraceError.notInstalled
        }
        var seq: UInt64 = 0
        let rc = retrace_push_touch(h, x, y, timestampMs, kind.rawValue, &seq)
        try Self.check(rc)
        return seq
    }

    /// Asynchronously nudges the kernel to flush dirty mmap pages to disk.
    public func flushAsync() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            _ = retrace_flush_async(h)
        }
    }

    /// Best-effort non-blocking flush for crash handlers (never deadlocks if lock is held).
    internal func tryFlushAsync() {
        guard lock.try() else { return }
        defer { lock.unlock() }
        if let h = handle {
            _ = retrace_flush_async(h)
        }
    }

    /// Clears all recorded segments.
    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw RetraceError.notInstalled
        }
        try Self.check(retrace_clear(h))
    }

    /// Standalone recovery and export from any Retrace storage directory to Animated WebP or H.264 MP4.
    public static func export(
        storageDirectory: URL,
        outputURL: URL,
        format: ExportFormat = .webp,
        maxDurationMs: UInt64 = 30_000,
        renderTouches: Bool = true
    ) throws -> ExportResult {
        var stats = RetraceExportStats()
        let rc: Int32 = storageDirectory.path.withCString { dirPtr in
            outputURL.path.withCString { outPtr in
                retrace_export(
                    dirPtr,
                    outPtr,
                    format.rawValue,
                    maxDurationMs,
                    renderTouches ? 1 : 0,
                    &stats
                )
            }
        }
        try check(rc)
        return ExportResult(
            fileURL: outputURL,
            format: format,
            frameCount: stats.frame_count,
            touchCount: stats.touch_count,
            durationMs: stats.duration_ms,
            width: stats.width,
            height: stats.height,
            outputBytes: stats.output_bytes,
            recoveredSegments: stats.recovered_segments,
            skippedCorruptTail: stats.skipped_corrupt_tail != 0,
            encodeElapsedMs: stats.encode_elapsed_ms
        )
    }

    /// Inspects a Retrace storage directory without encoding video.
    public static func inspect(storageDirectory: URL) throws -> InspectionResult {
        var insp = RetraceInspection()
        let rc: Int32 = storageDirectory.path.withCString { dirPtr in
            retrace_inspect(dirPtr, &insp)
        }
        try check(rc)
        return InspectionResult(
            segmentCount: insp.segment_count,
            totalRecords: insp.total_records,
            keyframeCount: insp.keyframe_count,
            deltaCount: insp.delta_count,
            skipCount: insp.skip_count,
            touchCount: insp.touch_count,
            durationMs: insp.duration_ms,
            skippedCorruptTail: insp.skipped_corrupt_tail != 0
        )
    }

    private static func check(_ rc: Int32) throws {
        if rc == Int32(RETRACE_OK) { return }
        throw makeError(code: rc)
    }

    private static func makeError(code: Int32) -> RetraceError {
        let msg: String
        if let cStr = retrace_last_error() {
            msg = String(cString: cStr)
        } else {
            msg = "Unknown native error"
        }
        if code == Int32(RETRACE_ERR_EMPTY) {
            return .emptyReplay
        }
        if code == Int32(RETRACE_ERR_INVALID_ARG) {
            return .invalidArgument(msg)
        }
        return .nativeFailure(code: code, message: msg)
    }
}
