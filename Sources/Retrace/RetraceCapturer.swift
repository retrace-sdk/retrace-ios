#if canImport(UIKit)
import CRetraceFFI
import Foundation
import UIKit

/// Non-interfering gesture recognizer that observes all window touches without blocking UIKit/SwiftUI.
@MainActor
private final class RetraceTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onTouch: (CGPoint, TouchKind) -> Void

    init(onTouch: @escaping (CGPoint, TouchKind) -> Void) {
        self.onTouch = onTouch
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        emit(touches, kind: .down)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        emit(touches, kind: .move)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        emit(touches, kind: .up)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        emit(touches, kind: .up)
        state = .failed
    }

    private func emit(_ touches: Set<UITouch>, kind: TouchKind) {
        guard let window = view as? UIWindow,
              let touch = touches.first,
              window.bounds.width > 0,
              window.bounds.height > 0
        else { return }
        let pt = touch.location(in: window)
        let nx = min(max(pt.x / window.bounds.width, 0), 1)
        let ny = min(max(pt.y / window.bounds.height, 0), 1)
        onTouch(CGPoint(x: nx, y: ny), kind)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Adaptive-FPS UIKit/SwiftUI screen capturer using a single reused BGRA8888 `CGContext`
/// (zero per-frame pixel buffer allocation) feeding directly into Rust `retrace-core`.
@MainActor
final class RetraceCapturer {
    private let config: RetraceConfig
    private let engine: RetraceEngine
    private let onMetrics: (FrameMetrics) -> Void

    private var displayLink: CADisplayLink?
    private weak var observedWindow: UIWindow?
    private var touchObserver: RetraceTouchObserver?

    private var isPaused: Bool = false
    private var lastCaptureMs: UInt64 = 0
    private var boostUntilMs: UInt64 = 0

    // Reused target-resolution BGRA8888 backing store (zero per-frame heap allocs)
    private var pixelBuffer: [UInt8] = []
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0
    private var cachedStride: Int = 0
    private var maskBuffer: [RetraceMaskRect] = []
    private var lastMoveTouchMs: UInt64 = 0

    init(
        config: RetraceConfig,
        engine: RetraceEngine,
        onMetrics: @escaping (FrameMetrics) -> Void
    ) {
        self.config = config
        self.engine = engine
        self.onMetrics = onMetrics
    }

    func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(onTick))
        let maxFps = max(config.idleFps, config.activeFps)
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(max(1, config.idleFps)),
                maximum: Float(maxFps),
                preferred: Float(maxFps)
            )
        } else {
            link.preferredFramesPerSecond = max(1, maxFps)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        detachTouchObserver()
    }

    func pause() {
        isPaused = true
    }

    func resume() {
        isPaused = false
    }

    @objc private func onTick() {
        guard !isPaused else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        guard let window = activeKeyWindow() else { return }

        attachTouchObserverIfNeeded(to: window)

        let nowMs = Self.nowMonotonicMs()
        let isBoosted = nowMs < boostUntilMs
        let targetFps = max(1, isBoosted ? config.activeFps : config.idleFps)
        let intervalMs = UInt64(1000 / targetFps)
        if nowMs < lastCaptureMs + intervalMs {
            return
        }
        lastCaptureMs = nowMs

        capture(window: window, timestampMs: nowMs, targetFps: targetFps, isBoosted: isBoosted)
    }

    private func capture(window: UIWindow, timestampMs: UInt64, targetFps: Int, isBoosted: Bool) {
        let bounds = window.bounds
        guard bounds.width >= 2, bounds.height >= 2 else { return }

        let (dstW, dstH) = computeTargetDims(
            srcW: bounds.width,
            srcH: bounds.height,
            maxW: CGFloat(config.maxWidth),
            maxH: CGFloat(config.maxHeight)
        )
        ensurePixelBuffer(width: dstW, height: dstH)

        // Collect PII mask rectangles BEFORE pixels leave UIKit
        RetraceMaskCollector.collect(
            in: window,
            paddingPt: CGFloat(config.maskPaddingPt),
            autoMaskPasswords: config.maskPasswordsAutomatically,
            maskAllText: config.maskAllText,
            outMasks: &maskBuffer
        )

        let stride = cachedStride
        let scaleX = CGFloat(dstW) / bounds.width
        let scaleY = CGFloat(dstH) / bounds.height

        let rendered: Bool = pixelBuffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo =
                CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: base,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: stride,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }

            // Clear reused buffer to avoid ghosting in transparent sheets/transitions.
            ctx.clear(CGRect(x: 0, y: 0, width: dstW, height: dstH))

            // Flip CoreGraphics origin from bottom-left to UIKit top-left and scale to target dims.
            ctx.translateBy(x: 0, y: CGFloat(dstH))
            ctx.scaleBy(x: scaleX, y: -scaleY)

            UIGraphicsPushContext(ctx)
            let ok = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
            UIGraphicsPopContext()
            return ok
        }

        guard rendered else { return }

        let metrics = pixelBuffer.withUnsafeBufferPointer { buf in
            try? engine.pushFrameRaw(
                pixels: buf,
                width: UInt32(dstW),
                height: UInt32(dstH),
                stride: UInt32(stride),
                pixelFormat: .bgra8888,
                timestampMs: timestampMs,
                cMasks: maskBuffer,
                currentTargetFps: targetFps,
                isBoosted: isBoosted
            )
        }
        if let metrics {
            onMetrics(metrics)
        }
    }

    private func ensurePixelBuffer(width: Int, height: Int) {
        if cachedWidth == width && cachedHeight == height && !pixelBuffer.isEmpty {
            return
        }
        cachedWidth = width
        cachedHeight = height
        // 16-byte aligned row stride for CoreGraphics / NEON friendliness
        cachedStride = ((width * 4) + 15) & ~15
        pixelBuffer = [UInt8](repeating: 0, count: cachedStride * height)
    }

    private func computeTargetDims(srcW: CGFloat, srcH: CGFloat, maxW: CGFloat, maxH: CGFloat) -> (Int, Int) {
        let scale = min(min(maxW / srcW, maxH / srcH), 1.0)
        let w = max(2, Int((srcW * scale).rounded()))
        let h = max(2, Int((srcH * scale).rounded()))
        return (max(2, w & ~1), max(2, h & ~1))
    }

    private func attachTouchObserverIfNeeded(to window: UIWindow) {
        guard config.recordTouches else { return }
        if observedWindow === window, touchObserver != nil { return }
        detachTouchObserver()

        let observer = RetraceTouchObserver { [weak self] normalizedPt, kind in
            guard let self, !self.isPaused else { return }
            let nowMs = Self.nowMonotonicMs()
            self.boostUntilMs = nowMs + self.config.boostDurationMs
            if kind == .move && nowMs < self.lastMoveTouchMs + 80 {
                return
            }
            if kind == .move {
                self.lastMoveTouchMs = nowMs
            }
            _ = try? self.engine.pushTouch(
                x: Float(normalizedPt.x),
                y: Float(normalizedPt.y),
                timestampMs: nowMs,
                kind: kind
            )
        }
        window.addGestureRecognizer(observer)
        observedWindow = window
        touchObserver = observer
    }

    private func detachTouchObserver() {
        if let obs = touchObserver, let win = observedWindow {
            win.removeGestureRecognizer(obs)
        }
        touchObserver = nil
        observedWindow = nil
    }

    private func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows
            .first(where: { $0.isKeyWindow })
    }

    private static func nowMonotonicMs() -> UInt64 {
        UInt64(ProcessInfo.processInfo.systemUptime * 1_000.0)
    }
}
#endif
