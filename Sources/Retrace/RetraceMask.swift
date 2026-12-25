import CRetraceFFI
import Foundation

#if canImport(UIKit)
import ObjectiveC
import UIKit
#endif

#if canImport(SwiftUI)
import SwiftUI
#endif

/// Thread-safe registry of SwiftUI screen-space rectangles marked with `.retraceMask()` or `.retraceUnmask()`.
public final class RetraceMaskRegistry: @unchecked Sendable {
    public static let shared = RetraceMaskRegistry()

    private let lock = NSLock()
    private var rects: [UUID: CGRect] = [:]
    private var unmaskRects: [UUID: CGRect] = [:]

    private init() {}

    public func update(id: UUID, globalRect: CGRect) {
        lock.lock()
        rects[id] = globalRect
        lock.unlock()
    }

    public func remove(id: UUID) {
        lock.lock()
        rects.removeValue(forKey: id)
        lock.unlock()
    }

    public func currentRects() -> [CGRect] {
        lock.lock()
        let values = Array(rects.values)
        lock.unlock()
        return values
    }

    public func updateUnmask(id: UUID, globalRect: CGRect) {
        lock.lock()
        unmaskRects[id] = globalRect
        lock.unlock()
    }

    public func removeUnmask(id: UUID) {
        lock.lock()
        unmaskRects.removeValue(forKey: id)
        lock.unlock()
    }

    public func currentUnmaskRects() -> [CGRect] {
        lock.lock()
        let values = Array(unmaskRects.values)
        lock.unlock()
        return values
    }

    public func removeAll() {
        lock.lock()
        rects.removeAll()
        unmaskRects.removeAll()
        lock.unlock()
    }
}

#if canImport(SwiftUI)
private struct RetraceMaskFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

private struct RetraceMaskModifier: ViewModifier {
    let enabled: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: RetraceMaskFrameKey.self,
                        value: enabled ? proxy.frame(in: .global) : .null
                    )
                }
            )
            .onPreferenceChange(RetraceMaskFrameKey.self) { rect in
                if enabled && !rect.isNull && rect.width > 0 && rect.height > 0 {
                    RetraceMaskRegistry.shared.update(id: id, globalRect: rect)
                } else {
                    RetraceMaskRegistry.shared.remove(id: id)
                }
            }
            .onDisappear {
                RetraceMaskRegistry.shared.remove(id: id)
            }
    }
}

private struct RetraceUnmaskFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

private struct RetraceUnmaskModifier: ViewModifier {
    let enabled: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: RetraceUnmaskFrameKey.self,
                        value: enabled ? proxy.frame(in: .global) : .null
                    )
                }
            )
            .onPreferenceChange(RetraceUnmaskFrameKey.self) { rect in
                if enabled && !rect.isNull && rect.width > 0 && rect.height > 0 {
                    RetraceMaskRegistry.shared.updateUnmask(id: id, globalRect: rect)
                } else {
                    RetraceMaskRegistry.shared.removeUnmask(id: id)
                }
            }
            .onDisappear {
                RetraceMaskRegistry.shared.removeUnmask(id: id)
            }
    }
}

public extension View {
    /// Marks this SwiftUI view as containing sensitive PII.
    /// Its bounding box is redacted inside native Rust memory before pixels ever touch mmap disk.
    func retraceMask(_ isMasked: Bool = true) -> some View {
        modifier(RetraceMaskModifier(enabled: isMasked))
    }

    /// Explicitly whitelists this SwiftUI view from automatic redaction when
    /// `RetraceConfig(maskAllText: true)` is enabled.
    func retraceUnmask(_ isUnmasked: Bool = true) -> some View {
        modifier(RetraceUnmaskModifier(enabled: isUnmasked))
    }
}
#endif

#if canImport(UIKit)
@MainActor private var retraceMaskedAssocKey: UInt8 = 0
@MainActor private var retraceUnmaskedAssocKey: UInt8 = 0

public extension UIView {
    /// Marks this UIKit view as containing sensitive PII to be redacted in native Rust memory.
    var retraceMasked: Bool {
        get {
            (objc_getAssociatedObject(self, &retraceMaskedAssocKey) as? Bool) ?? false
        }
        set {
            objc_setAssociatedObject(
                self,
                &retraceMaskedAssocKey,
                newValue,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    /// Whitelists this UIKit view (and its subtree, except explicitly masked or secure children)
    /// from automatic redaction when `RetraceConfig(maskAllText: true)` is enabled.
    var retraceUnmasked: Bool {
        get {
            (objc_getAssociatedObject(self, &retraceUnmaskedAssocKey) as? Bool) ?? false
        }
        set {
            objc_setAssociatedObject(
                self,
                &retraceUnmaskedAssocKey,
                newValue,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }
}

enum RetraceMaskCollector {
    @MainActor
    static func collect(
        in window: UIWindow,
        paddingPt: CGFloat,
        autoMaskPasswords: Bool,
        maskAllText: Bool,
        outMasks: inout [RetraceMaskRect]
    ) {
        outMasks.removeAll(keepingCapacity: true)
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        // 1. SwiftUI registered explicit masks (global window/screen coordinate space)
        for rect in RetraceMaskRegistry.shared.currentRects() {
            appendNormalized(rect: rect, in: bounds, padding: paddingPt, out: &outMasks)
        }

        let swiftUIUnmasks = maskAllText ? RetraceMaskRegistry.shared.currentUnmaskRects() : []

        // 2. UIKit hierarchy walk (explicit masks + sensitive inputs + optional maskAllText)
        walk(
            view: window,
            window: window,
            windowBounds: bounds,
            padding: paddingPt,
            autoMaskPasswords: autoMaskPasswords,
            maskAllText: maskAllText,
            inUnmaskedSubtree: false,
            swiftUIUnmasks: swiftUIUnmasks,
            out: &outMasks
        )
    }

    @MainActor
    private static func walk(
        view: UIView,
        window: UIWindow,
        windowBounds: CGRect,
        padding: CGFloat,
        autoMaskPasswords: Bool,
        maskAllText: Bool,
        inUnmaskedSubtree: Bool,
        swiftUIUnmasks: [CGRect],
        out: inout [RetraceMaskRect]
    ) {
        if view.isHidden || view.alpha < 0.01 { return }

        let explicitlyMasked = view.retraceMasked
        let explicitlyUnmasked = view.retraceUnmasked
        let subtreeUnmasked = inUnmaskedSubtree || explicitlyUnmasked

        let isPassword = autoMaskPasswords && isSensitiveTextInput(view)
        let isAutoText = maskAllText && isGeneralTextOrWebView(view)

        var shouldMask = false
        if explicitlyMasked {
            shouldMask = true
        } else if isPassword {
            shouldMask = !explicitlyUnmasked
        } else if isAutoText && !subtreeUnmasked {
            let rectInWindow = view.convert(view.bounds, to: window)
            let coveredBySwiftUIUnmask = swiftUIUnmasks.contains { u in
                u.insetBy(dx: -2, dy: -2).contains(rectInWindow)
            }
            shouldMask = !coveredBySwiftUIUnmask
        }

        if shouldMask {
            let rectInWindow = view.convert(view.bounds, to: window)
            appendNormalized(rect: rectInWindow, in: windowBounds, padding: padding, out: &out)
            return
        }

        for sub in view.subviews {
            walk(
                view: sub,
                window: window,
                windowBounds: windowBounds,
                padding: padding,
                autoMaskPasswords: autoMaskPasswords,
                maskAllText: maskAllText,
                inUnmaskedSubtree: subtreeUnmasked,
                swiftUIUnmasks: swiftUIUnmasks,
                out: &out
            )
        }
    }

    @MainActor
    private static func isGeneralTextOrWebView(_ view: UIView) -> Bool {
        if view is UILabel || view is UITextField || view is UITextView {
            return true
        }
        // Detect WKWebView / SFSafariViewController web surfaces without linking WebKit.
        let typeName = String(describing: type(of: view))
        return typeName == "WKWebView" || typeName.hasSuffix("WebView")
    }

    @MainActor
    private static func isSensitiveTextInput(_ view: UIView) -> Bool {
        if let tf = view as? UITextField {
            if tf.isSecureTextEntry { return true }
            if let ct = tf.textContentType {
                if ct == .password || ct == .newPassword || ct == .creditCardNumber
                    || ct == .emailAddress || ct == .oneTimeCode
                {
                    return true
                }
            }
        } else if let tv = view as? UITextView {
            if tv.isSecureTextEntry { return true }
            if let ct = tv.textContentType {
                if ct == .password || ct == .newPassword || ct == .creditCardNumber
                    || ct == .emailAddress || ct == .oneTimeCode
                {
                    return true
                }
            }
        }
        return false
    }

    private static func appendNormalized(
        rect: CGRect,
        in windowBounds: CGRect,
        padding: CGFloat,
        out: inout [RetraceMaskRect]
    ) {
        let padded = rect.insetBy(dx: -padding, dy: -padding).intersection(windowBounds)
        guard !padded.isNull, padded.width > 1, padded.height > 1 else { return }
        let nx = Float((padded.minX - windowBounds.minX) / windowBounds.width)
        let ny = Float((padded.minY - windowBounds.minY) / windowBounds.height)
        let nw = Float(padded.width / windowBounds.width)
        let nh = Float(padded.height / windowBounds.height)
        out.append(RetraceMaskRect(x: nx, y: ny, width: nw, height: nh))
    }
}
#endif
