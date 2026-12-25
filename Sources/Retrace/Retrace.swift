import Foundation

private let crashMarkerFileName = ".crash_pending"

private final class RetraceState: @unchecked Sendable {
    static let shared = RetraceState()

    let lock = NSLock()
    var engine: RetraceEngine?
    var storageDirectory: URL?
    var detectedCrashOnStartup: Bool = false
    var lastMetrics: FrameMetrics?
    var metricsHandler: (@Sendable (FrameMetrics) -> Void)?
    var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
    var installedExceptionHandler: Bool = false

    #if canImport(UIKit)
    @MainActor var capturer: RetraceCapturer?
    #endif
}

private func retraceUncaughtExceptionHandler(_ exception: NSException) {
    let state = RetraceState.shared
    var dir: URL?
    var engine: RetraceEngine?
    var prevHandler: (@convention(c) (NSException) -> Void)?

    // Non-blocking lock acquisition avoids both data races and crash-time deadlocks.
    if state.lock.try() {
        dir = state.storageDirectory
        engine = state.engine
        prevHandler = state.previousExceptionHandler
        state.lock.unlock()
    }

    if let dir {
        let marker = dir.appendingPathComponent(crashMarkerFileName)
        let body = "\(Int(Date().timeIntervalSince1970 * 1000))\n\(exception.name.rawValue)\n\(exception.reason ?? "")"
        try? body.write(to: marker, atomically: true, encoding: .utf8)
    }
    engine?.tryFlushAsync()
    prevHandler?(exception)
}

/// Retrace — Rust-powered, zero-infrastructure Flight Recorder SDK for iOS & macOS.
///
/// Continuously records the last 30–60s of UI activity into a crash-resilient rotating `mmap`
/// ring buffer with in-memory PII redaction, and exports a standalone playable Animated WebP
/// or faststart H.264 MP4 whenever a crash or user bug report happens.
public enum Retrace {
    /// Returns the active storage directory (or the default `Application Support/retrace_ring`).
    public static func defaultStorageDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("retrace_ring", isDirectory: true)
    }

    /// Returns the latest Rust engine frame metrics, if available.
    public static var lastMetrics: FrameMetrics? {
        let s = RetraceState.shared
        s.lock.lock()
        defer { s.lock.unlock() }
        return s.lastMetrics
    }

    /// Registers a callback invoked on each captured frame with real-time Rust telemetry.
    public static func setMetricsHandler(_ handler: (@Sendable (FrameMetrics) -> Void)?) {
        let s = RetraceState.shared
        s.lock.lock()
        s.metricsHandler = handler
        s.lock.unlock()
    }

    /// Installs Retrace. Call once during app startup (e.g. `App.init()` or `didFinishLaunching`).
    public static func install(config: RetraceConfig = RetraceConfig()) throws {
        let state = RetraceState.shared
        state.lock.lock()
        if state.engine != nil {
            state.lock.unlock()
            return
        }

        let dir = config.storageDirectory ?? defaultStorageDirectory()
        let marker = dir.appendingPathComponent(crashMarkerFileName)
        let hadCrash = FileManager.default.fileExists(atPath: marker.path)

        let engine = try RetraceEngine(
            storageDirectory: dir,
            maxWidth: config.maxWidth,
            maxHeight: config.maxHeight,
            segmentSizeBytes: config.segmentSizeBytes,
            keyframeIntervalMs: config.keyframeIntervalMs,
            maskStyle: config.maskStyle
        )

        state.engine = engine
        state.storageDirectory = dir
        state.detectedCrashOnStartup = hadCrash

        if config.installCrashHandler && !state.installedExceptionHandler {
            let currentHandler = NSGetUncaughtExceptionHandler()
            // Guard against ever chaining our own handler back to itself.
            let selfPtr = unsafeBitCast(
                retraceUncaughtExceptionHandler as @convention(c) (NSException) -> Void,
                to: UnsafeRawPointer.self
            )
            let curPtr = currentHandler.map { unsafeBitCast($0, to: UnsafeRawPointer.self) }
            if curPtr != selfPtr {
                state.previousExceptionHandler = currentHandler
            } else {
                state.previousExceptionHandler = nil
            }
            NSSetUncaughtExceptionHandler(retraceUncaughtExceptionHandler)
            state.installedExceptionHandler = true
        }
        state.lock.unlock()

        #if canImport(UIKit)
        Task { @MainActor in
            let stillActive: Bool = {
                let s = RetraceState.shared
                s.lock.lock()
                defer { s.lock.unlock() }
                return s.engine === engine
            }()
            guard stillActive else { return }

            let capturer = RetraceCapturer(config: config, engine: engine) { metrics in
                let s = RetraceState.shared
                s.lock.lock()
                s.lastMetrics = metrics
                let cb = s.metricsHandler
                s.lock.unlock()
                cb?(metrics)
            }
            RetraceState.shared.capturer = capturer
            capturer.start()
        }
        #endif
    }

    /// Returns `true` if the previous session crashed and left surviving mmap frames on disk.
    public static func hasPendingCrashReplay(in directory: URL? = nil) -> Bool {
        let s = RetraceState.shared
        s.lock.lock()
        let detected = s.detectedCrashOnStartup
        let activeDir = directory ?? s.storageDirectory ?? defaultStorageDirectory()
        s.lock.unlock()
        if detected && directory == nil { return true }
        return FileManager.default.fileExists(
            atPath: activeDir.appendingPathComponent(crashMarkerFileName).path
        )
    }

    /// Clears the crash marker after you have exported or handled the crash replay.
    public static func acknowledgeCrashReplay(in directory: URL? = nil) {
        let s = RetraceState.shared
        s.lock.lock()
        if directory == nil {
            s.detectedCrashOnStartup = false
        }
        let activeDir = directory ?? s.storageDirectory ?? defaultStorageDirectory()
        s.lock.unlock()
        try? FileManager.default.removeItem(
            at: activeDir.appendingPathComponent(crashMarkerFileName)
        )
    }

    /// Pauses automatic UI capture without closing the mmap ring buffer.
    public static func pause() {
        #if canImport(UIKit)
        Task { @MainActor in
            RetraceState.shared.capturer?.pause()
        }
        #endif
    }

    /// Resumes automatic UI capture.
    public static func resume() {
        #if canImport(UIKit)
        Task { @MainActor in
            RetraceState.shared.capturer?.resume()
        }
        #endif
    }

    /// Recovers surviving frames from the rotating mmap ring buffer and exports an Animated WebP
    /// or faststart H.264 MP4 file off the main thread.
    public static func exportReplay(
        outputURL: URL? = nil,
        maxDurationMs: UInt64 = 30_000,
        renderTouches: Bool = true,
        format: ExportFormat = .webp,
        storageDirectory: URL? = nil
    ) async throws -> ExportResult {
        let (dir, engine): (URL, RetraceEngine?) = {
            let s = RetraceState.shared
            s.lock.lock()
            defer { s.lock.unlock() }
            return (storageDirectory ?? s.storageDirectory ?? defaultStorageDirectory(), s.engine)
        }()

        let targetURL = outputURL ?? FileManager.default.temporaryDirectory.appendingPathComponent(
            "retrace_\(Int(Date().timeIntervalSince1970 * 1000)).\(format.fileExtension)"
        )

        return try await Task.detached(priority: .userInitiated) {
            engine?.flushAsync()
            return try RetraceEngine.export(
                storageDirectory: dir,
                outputURL: targetURL,
                format: format,
                maxDurationMs: maxDurationMs,
                renderTouches: renderTouches
            )
        }.value
    }

    /// Convenience wrapper for exporting a faststart H.264 MP4 replay.
    public static func exportMp4(
        outputURL: URL? = nil,
        maxDurationMs: UInt64 = 30_000,
        renderTouches: Bool = true,
        storageDirectory: URL? = nil
    ) async throws -> ExportResult {
        try await exportReplay(
            outputURL: outputURL,
            maxDurationMs: maxDurationMs,
            renderTouches: renderTouches,
            format: .mp4,
            storageDirectory: storageDirectory
        )
    }

    /// Inspects the current mmap ring buffer without running video encoding.
    public static func inspect(storageDirectory: URL? = nil) throws -> InspectionResult {
        let dir: URL = {
            let s = RetraceState.shared
            s.lock.lock()
            defer { s.lock.unlock() }
            return storageDirectory ?? s.storageDirectory ?? defaultStorageDirectory()
        }()
        return try RetraceEngine.inspect(storageDirectory: dir)
    }

    /// Clears recorded mmap segments and acknowledges any pending crash marker.
    public static func clear() throws {
        let engine: RetraceEngine? = {
            let s = RetraceState.shared
            s.lock.lock()
            defer { s.lock.unlock() }
            return s.engine
        }()
        try engine?.clear()
        acknowledgeCrashReplay()
    }

    /// Stops capture and releases all native Rust resources.
    public static func shutdown() {
        #if canImport(UIKit)
        Task { @MainActor in
            RetraceState.shared.capturer?.stop()
            RetraceState.shared.capturer = nil
        }
        #endif

        let s = RetraceState.shared
        s.lock.lock()
        let eng = s.engine
        let shouldRestoreHandler = s.installedExceptionHandler
        let prevHandler = s.previousExceptionHandler
        s.engine = nil
        s.lastMetrics = nil
        s.installedExceptionHandler = false
        s.previousExceptionHandler = nil
        s.lock.unlock()

        if shouldRestoreHandler {
            NSSetUncaughtExceptionHandler(prevHandler)
        }
        eng?.close()
    }
}
