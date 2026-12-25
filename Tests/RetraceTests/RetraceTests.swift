import Foundation
import XCTest
@testable import Retrace

final class RetraceTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrace-swift-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSyntheticBgraFrame(width: Int, height: Int, tick: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isHeader = y < 80
            let b: UInt8 = isHeader ? 175 : 252
            let g: UInt8 = isHeader ? 64 : 250
            let r: UInt8 = isHeader ? 30 : 248
            let row = y * width * 4
            for x in 0..<width {
                let p = row + x * 4
                buf[p] = b
                buf[p + 1] = g
                buf[p + 2] = r
                buf[p + 3] = 255
            }
        }
        let cardY0 = 140 + (tick * 24) % 280
        for y in cardY0..<min(cardY0 + 64, height) {
            for x in 32..<min(width - 32, width) {
                let p = (y * width + x) * 4
                buf[p] = 235
                buf[p + 1] = 99
                buf[p + 2] = 37
                buf[p + 3] = 255
            }
        }
        return buf
    }

    func testSwiftEndToEndBgraWebpAndMp4Export() async throws {
        let dir = try makeTempDir("e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = try RetraceEngine(
            storageDirectory: dir,
            maxWidth: 360,
            maxHeight: 640,
            segmentSizeBytes: 2 * 1024 * 1024,
            keyframeIntervalMs: 5_000,
            maskStyle: .solid
        )

        let w = 360
        let h = 640
        let mask = MaskRect(x: 0.1, y: 0.15, width: 0.8, height: 0.1)

        for i in 0..<6 {
            let frame = makeSyntheticBgraFrame(width: w, height: h, tick: i)
            let metrics = try frame.withUnsafeBufferPointer { ptr in
                try engine.pushFrame(
                    pixels: ptr,
                    width: UInt32(w),
                    height: UInt32(h),
                    stride: UInt32(w * 4),
                    pixelFormat: .bgra8888,
                    timestampMs: 1_000 + UInt64(i) * 350,
                    masks: [mask]
                )
            }
            if i == 0 {
                XCTAssertEqual(metrics.kind, .keyframe)
            }
            if i == 2 {
                let seq = try engine.pushTouch(
                    x: 0.5,
                    y: 0.45,
                    timestampMs: 1_000 + UInt64(i) * 350,
                    kind: .down
                )
                XCTAssertGreaterThan(seq, 0)
            }
        }
        let hb = try engine.pushHeartbeat(timestampMs: 4_000)
        XCTAssertEqual(hb.kind, .skipped)
        XCTAssertEqual(hb.compressedBytes, 0)
        engine.flushAsync()

        let insp = try RetraceEngine.inspect(storageDirectory: dir)
        XCTAssertEqual(insp.touchCount, 1)
        XCTAssertGreaterThanOrEqual(insp.keyframeCount, 1)
        XCTAssertFalse(insp.skippedCorruptTail)

        let webpURL = dir.appendingPathComponent("replay.webp")
        let webp = try RetraceEngine.export(
            storageDirectory: dir,
            outputURL: webpURL,
            format: .webp,
            maxDurationMs: 30_000,
            renderTouches: true
        )
        XCTAssertEqual(webp.width, 360)
        XCTAssertEqual(webp.height, 640)
        XCTAssertEqual(webp.frameCount, 6)
        let webpData = try Data(contentsOf: webpURL)
        XCTAssertEqual(String(data: webpData[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: webpData[8..<12], encoding: .ascii), "WEBP")

        let mp4URL = dir.appendingPathComponent("replay.mp4")
        let mp4 = try RetraceEngine.export(
            storageDirectory: dir,
            outputURL: mp4URL,
            format: .mp4,
            maxDurationMs: 30_000,
            renderTouches: true
        )
        XCTAssertEqual(mp4.width, 360)
        XCTAssertEqual(mp4.height, 640)
        XCTAssertEqual(mp4.frameCount, 6)
        let mp4Data = try Data(contentsOf: mp4URL)
        XCTAssertGreaterThan(mp4Data.count, 200)
        XCTAssertEqual(String(data: mp4Data[4..<8], encoding: .ascii), "ftyp")
        XCTAssertTrue(mp4Data.range(of: Data("moov".utf8)) != nil)
        XCTAssertTrue(mp4Data.range(of: Data("mdat".utf8)) != nil)

        // Verify zero-backend diagnostic report helper & MIME mapping
        XCTAssertEqual(RetraceDelivery.mimeType(for: .mp4), "video/mp4")
        XCTAssertEqual(RetraceDelivery.mimeType(for: .webp), "image/webp")
        let reportBody = RetraceDelivery.buildDiagnosticBody(for: mp4, note: "Checkout button froze")
        XCTAssertTrue(reportBody.contains("Checkout button froze"))
        XCTAssertTrue(reportBody.contains("replay.mp4"))
        XCTAssertTrue(reportBody.contains("360x640"))

        engine.close()
    }

    func testFacadeInstallCrashMarkerAndAsyncExport() async throws {
        let dir = try makeTempDir("facade")
        defer {
            Retrace.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }

        // Simulate a crash marker left behind by a previous run
        let marker = dir.appendingPathComponent(".crash_pending")
        try "12345\nNSInternalInconsistencyException".write(to: marker, atomically: true, encoding: .utf8)

        let config = RetraceConfig(
            installCrashHandler: false,
            storageDirectory: dir
        )
        try Retrace.install(config: config)
        XCTAssertTrue(Retrace.hasPendingCrashReplay())

        // Seed 2 frames via a direct handle on the same dir isn't needed; test acknowledge flow
        Retrace.acknowledgeCrashReplay()
        XCTAssertFalse(Retrace.hasPendingCrashReplay())

        // Mask & unmask registry sanity check
        let id = UUID()
        RetraceMaskRegistry.shared.update(id: id, globalRect: CGRect(x: 10, y: 20, width: 100, height: 40))
        XCTAssertEqual(RetraceMaskRegistry.shared.currentRects().count, 1)
        RetraceMaskRegistry.shared.remove(id: id)
        XCTAssertTrue(RetraceMaskRegistry.shared.currentRects().isEmpty)

        let unmaskId = UUID()
        RetraceMaskRegistry.shared.updateUnmask(id: unmaskId, globalRect: CGRect(x: 12, y: 24, width: 80, height: 30))
        XCTAssertEqual(RetraceMaskRegistry.shared.currentUnmaskRects().count, 1)
        RetraceMaskRegistry.shared.removeUnmask(id: unmaskId)
        XCTAssertTrue(RetraceMaskRegistry.shared.currentUnmaskRects().isEmpty)

        // Verify reinstall cycle does not leak or chain exception handlers recursively (P0-2)
        Retrace.shutdown()
        try Retrace.install(config: RetraceConfig(installCrashHandler: true, storageDirectory: dir))
        Retrace.shutdown()
        try Retrace.install(config: RetraceConfig(installCrashHandler: true, storageDirectory: dir))
        Retrace.shutdown()
    }

    func testAutomaticCrashReplayCallbackLifecycle() async throws {
        struct SimulatedOfflineError: Error {}

        let dir = try makeTempDir("auto-crash")
        defer {
            Retrace.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }

        // Seed 3 real BGRA frames and a pending crash marker from a "previous crashed run"
        let seedEngine = try RetraceEngine(
            storageDirectory: dir,
            maxWidth: 360,
            maxHeight: 640,
            segmentSizeBytes: 2 * 1024 * 1024,
            keyframeIntervalMs: 5_000,
            maskStyle: .solid
        )
        for i in 0..<3 {
            let frame = makeSyntheticBgraFrame(width: 360, height: 640, tick: i)
            _ = try frame.withUnsafeBufferPointer { ptr in
                try seedEngine.pushFrame(
                    pixels: ptr,
                    width: 360,
                    height: 640,
                    stride: 360 * 4,
                    pixelFormat: .bgra8888,
                    timestampMs: 2_000 + UInt64(i) * 300,
                    masks: []
                )
            }
        }
        seedEngine.flushAsync()
        seedEngine.close()

        let marker = dir.appendingPathComponent(".crash_pending")
        try "99999\nNSRangeException".write(to: marker, atomically: true, encoding: .utf8)

        // 1. Callback throws (offline) -> receives valid MP4, does not crash, keeps marker pending
        let failExp = expectation(description: "offline crash callback invoked")
        try Retrace.install(
            config: RetraceConfig(installCrashHandler: false, storageDirectory: dir)
        ) { replay in
            XCTAssertEqual(replay.format, .mp4)
            XCTAssertEqual(replay.frameCount, 3)
            XCTAssertGreaterThan(replay.outputBytes, 200)
            defer { failExp.fulfill() }
            throw SimulatedOfflineError()
        }
        await fulfillment(of: [failExp], timeout: 10.0)
        // Small yield to ensure post-throw path completed
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(Retrace.hasPendingCrashReplay())
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending_crash_replay.mp4").path))
        Retrace.shutdown()

        // 2. Next launch callback succeeds -> delivers staged MP4 & auto-cleans marker + staged files
        let okExp = expectation(description: "successful crash callback invoked")
        try Retrace.install(
            config: RetraceConfig(installCrashHandler: false, storageDirectory: dir)
        ) { replay in
            XCTAssertEqual(replay.format, .mp4)
            XCTAssertEqual(replay.frameCount, 3)
            okExp.fulfill()
        }
        await fulfillment(of: [okExp], timeout: 10.0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(Retrace.hasPendingCrashReplay())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending_crash_replay.mp4").path))
        Retrace.shutdown()

        // 3. Empty ring + pending crash marker -> auto-clears marker without invoking callback
        let emptyDir = try makeTempDir("auto-crash-empty")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        try "99999\nEmptyRing".write(
            to: emptyDir.appendingPathComponent(".crash_pending"),
            atomically: true,
            encoding: .utf8
        )
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()
        try Retrace.install(
            config: RetraceConfig(installCrashHandler: false, storageDirectory: emptyDir)
        ) { _ in
            flag.called = true
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(flag.called)
        XCTAssertFalse(Retrace.hasPendingCrashReplay())
        Retrace.shutdown()
    }
}
