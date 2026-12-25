import Foundation

#if canImport(UIKit)
import UIKit
#endif

#if canImport(MessageUI)
import MessageUI
#endif

/// Zero-backend bug-report delivery helpers (Email & iOS Share Sheet).
///
/// Uses native OS mail/share sheets so indie developers and teams can receive 26 KB MP4 or
/// 39 KB WebP bug reports directly in their inbox, Slack, or Discord — with zero backend server
/// and zero networking code inside Retrace.
public enum RetraceDelivery {
    /// Returns the MIME type for an exported replay (`video/mp4` or `image/webp`).
    public static func mimeType(for format: ExportFormat) -> String {
        switch format {
        case .mp4: return "video/mp4"
        case .webp: return "image/webp"
        }
    }

    /// Builds a clean, non-PII diagnostic summary containing app version, OS version, and replay metadata.
    public static func buildDiagnosticBody(
        for replay: ExportResult,
        note: String? = nil
    ) -> String {
        let bundle = Bundle.main
        let appId = bundle.bundleIdentifier ?? "app"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let sizeKb = String(format: "%.1f KB", Double(replay.outputBytes) / 1024.0)
        let durationSec = String(format: "%.1fs", Double(replay.durationMs) / 1000.0)

        var lines: [String] = []
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(note.trimmingCharacters(in: .whitespacesAndNewlines))
            lines.append("")
        } else {
            lines.append("Describe what happened before the issue:")
            lines.append("")
            lines.append("")
        }
        lines.append("--- Retrace Flight Report ---")
        lines.append("App       : \(appId) (\(version) / \(build))")
        lines.append("OS        : \(osVersion)")
        lines.append("Replay    : \(replay.fileURL.lastPathComponent) (\(sizeKb) · \(replay.frameCount) frames · \(durationSec) · \(replay.width)x\(replay.height))")
        return lines.joined(separator: "\n")
    }

    #if canImport(UIKit)
    /// Creates a system Share Sheet (`UIActivityViewController`) with the exported replay and
    /// diagnostic summary ready to share via Mail, Slack, Discord, Messages, or AirDrop.
    @MainActor
    public static func makeShareSheet(
        for replay: ExportResult,
        note: String? = nil
    ) -> UIActivityViewController {
        let summary = buildDiagnosticBody(for: replay, note: note)
        return UIActivityViewController(
            activityItems: [summary, replay.fileURL],
            applicationActivities: nil
        )
    }

    /// Presents the system Share Sheet from `presenter` (handles iPad popover anchor safely).
    @MainActor
    public static func presentShareSheet(
        from presenter: UIViewController,
        replay: ExportResult,
        note: String? = nil,
        animated: Bool = true
    ) {
        let sheet = makeShareSheet(for: replay, note: note)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: animated)
    }
    #endif

    #if canImport(MessageUI) && canImport(UIKit)
    /// Creates an in-app Apple Mail composer (`MFMailComposeViewController`) pre-addressed to
    /// `recipients` with the `.mp4` or `.webp` replay attached and non-PII diagnostics pre-filled.
    ///
    /// Returns `nil` when Apple Mail is not configured on the device — in that case fall back to
    /// ``presentShareSheet(from:replay:note:animated:)`` so Gmail/Outlook/Slack still work cleanly.
    @MainActor
    public static func makeMailComposer(
        to recipients: [String],
        replay: ExportResult,
        subject: String? = nil,
        note: String? = nil,
        delegate: MFMailComposeViewControllerDelegate? = nil
    ) -> MFMailComposeViewController? {
        guard MFMailComposeViewController.canSendMail(),
              let data = try? Data(contentsOf: replay.fileURL)
        else {
            return nil
        }
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "App"
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = delegate
        mail.setToRecipients(recipients)
        mail.setSubject(subject ?? "[Bug Report] \(appName)")
        mail.setMessageBody(buildDiagnosticBody(for: replay, note: note), isHTML: false)
        mail.addAttachmentData(
            data,
            mimeType: mimeType(for: replay.format),
            fileName: replay.fileURL.lastPathComponent
        )
        return mail
    }
    #endif
}
