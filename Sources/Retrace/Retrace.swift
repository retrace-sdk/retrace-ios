import Foundation

private let crashMarkerFileName = ".crash_pending"
private let pendingCrashFilePrefix = "pending_crash_replay"
private let pendingCrashMetaFileName = "pending_crash_replay.meta"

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
    var crashReplayTask: Task<Void, Never>?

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
    ///
    /// Pass an optional `onCrashReplay` async closure to enable **zero-user-interaction, automatic
    /// crash reporting**: whenever the previous session ended in a crash, Retrace exports the exact
    /// pre-crash frames in the background (before new-session frames overwrite the ring) and invokes
    /// `onCrashReplay` with the exported MP4/WebP.
    ///
    /// - Return normally from `onCrashReplay` to automatically acknowledge the crash marker.
    /// - Throw from `onCrashReplay` (e.g., offline / 5xx) to keep the crash marker pending for retry;
    ///   errors are caught and never crash the host app.
    /// - Retrace contains zero networking code: use your app's own `URLSession` (Slack/Discord
    ///   webhook, S3, Sentry, etc.) inside `onCrashReplay`.
    public static func install(
        config: RetraceConfig = RetraceConfig(),
        onCrashReplay: (@Sendable (ExportResult) async throws -> Void)? = nil
    ) throws {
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

        let startCapturer: @Sendable () -> Void = {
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

        if hadCrash, let handler = onCrashReplay {
            let stagedReplay = loadStagedCrashReplay(in: dir, format: config.crashReplayFormat)
            if stagedReplay != nil {
                startCapturer()
            }
            let task = Task.detached(priority: .utility) {
                var exported: ExportResult? = stagedReplay
                if exported == nil {
                    do {
                        let insp = try RetraceEngine.inspect(storageDirectory: dir)
                        if insp.keyframeCount > 0 {
                            let targetURL = dir.appendingPathComponent(
                                "\(pendingCrashFilePrefix).\(config.crashReplayFormat.fileExtension)"
                            )
                            let result = try RetraceEngine.export(
                                storageDirectory: dir,
                                outputURL: targetURL,
                                format: config.crashReplayFormat,
                                maxDurationMs: config.crashReplayMaxDurationMs,
                                renderTouches: config.recordTouches
                            )
                            saveStagedCrashMeta(in: dir, result: result)
                            exported = result
                        } else {
                            acknowledgeCrashReplay(in: dir)
                        }
                    } catch {
                        acknowledgeCrashReplay(in: dir)
                    }
                    startCapturer()
                }

                guard let result = exported else { return }
                let stillActive: Bool = {
                    let s = RetraceState.shared
                    s.lock.lock()
                    defer { s.lock.unlock() }
                    return s.engine === engine
                }()
                guard stillActive, !Task.isCancelled else { return }

                do {
                    try await handler(result)
                    acknowledgeCrashReplay(in: dir)
                } catch {
                    // Host upload failed (e.g., offline / 5xx): keep staged MP4 & crash marker
                    // intact so the exact original pre-crash video retries on next launch.
                }
            }
            state.lock.lock()
            if state.engine === engine {
                state.crashReplayTask = task
            } else {
                task.cancel()
            }
            state.lock.unlock()
        } else {
            startCapturer()
        }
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

    /// Clears the crash marker and any staged crash replay after handling.
    public static func acknowledgeCrashReplay(in directory: URL? = nil) {
        let s = RetraceState.shared
        s.lock.lock()
        if directory == nil || directory == s.storageDirectory {
            s.detectedCrashOnStartup = false
        }
        let activeDir = directory ?? s.storageDirectory ?? defaultStorageDirectory()
        s.lock.unlock()
        let fm = FileManager.default
        try? fm.removeItem(at: activeDir.appendingPathComponent(crashMarkerFileName))
        try? fm.removeItem(at: activeDir.appendingPathComponent(pendingCrashMetaFileName))
        for ext in ["mp4", "webp"] {
            try? fm.removeItem(at: activeDir.appendingPathComponent("\(pendingCrashFilePrefix).\(ext)"))
        }
    }

    private static func saveStagedCrashMeta(in dir: URL, result: ExportResult) {
        let line = [
            String(result.frameCount),
            String(result.touchCount),
            String(result.durationMs),
            String(result.width),
            String(result.height),
            String(result.outputBytes),
            String(result.recoveredSegments),
            result.skippedCorruptTail ? "1" : "0",
            String(result.encodeElapsedMs),
        ].joined(separator: ",")
        let metaURL = dir.appendingPathComponent(pendingCrashMetaFileName)
        try? line.write(to: metaURL, atomically: true, encoding: .utf8)
        #if os(iOS) || os(tvOS) || os(watchOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: result.fileURL.path
        )
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: metaURL.path
        )
        #endif
    }

    private static func loadStagedCrashReplay(in dir: URL, format: ExportFormat) -> ExportResult? {
        let videoURL = dir.appendingPathComponent("\(pendingCrashFilePrefix).\(format.fileExtension)")
        let metaURL = dir.appendingPathComponent(pendingCrashMetaFileName)
        let fm = FileManager.default
        guard fm.fileExists(atPath: videoURL.path),
              fm.fileExists(atPath: metaURL.path),
              let attrs = try? fm.attributesOfItem(atPath: videoURL.path),
              let size = attrs[.size] as? UInt64, size > 0,
              let raw = try? String(contentsOf: metaURL, encoding: .utf8)
        else { return nil }
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        guard p.count >= 9,
              let frameCount = UInt64(p[0]),
              let touchCount = UInt64(p[1]),
              let durationMs = UInt64(p[2]),
              let width = UInt32(p[3]),
              let height = UInt32(p[4]),
              let outputBytes = UInt64(p[5]),
              let recoveredSegments = UInt64(p[6]),
              let encodeElapsedMs = UInt64(p[8])
        else { return nil }
        return ExportResult(
            fileURL: videoURL,
            format: format,
            frameCount: frameCount,
            touchCount: touchCount,
            durationMs: durationMs,
            width: width,
            height: height,
            outputBytes: outputBytes,
            recoveredSegments: recoveredSegments,
            skippedCorruptTail: p[7] == "1",
            encodeElapsedMs: encodeElapsedMs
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
        let crashTask = s.crashReplayTask
        let shouldRestoreHandler = s.installedExceptionHandler
        let prevHandler = s.previousExceptionHandler
        s.engine = nil
        s.crashReplayTask = nil
        s.lastMetrics = nil
        s.installedExceptionHandler = false
        s.previousExceptionHandler = nil
        s.lock.unlock()

        crashTask?.cancel()
        if shouldRestoreHandler {
            NSSetUncaughtExceptionHandler(prevHandler)
        }
        eng?.close()
    }
}
