<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/retrace-sdk/retrace/main/assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/retrace-sdk/retrace/main/assets/logo-light.svg">
    <img alt="Retrace — iOS Flight Recorder" src="https://raw.githubusercontent.com/retrace-sdk/retrace/main/assets/logo-light.svg" width="320">
  </picture>

  <p><strong>Official Swift Package Manager distribution for <a href="https://github.com/retrace-sdk/retrace">Retrace</a> (iOS 13+ / macOS 13+).</strong><br/>
  Zero-infrastructure Rust Flight Recorder that exports the last 30s before any crash into a <strong>26 KB H.264 MP4</strong> or <strong>39 KB Animated WebP</strong>.</p>
</div>

---

## Installation (Swift Package Manager)

Add `https://github.com/retrace-sdk/retrace-ios` in Xcode (**File → Add Package Dependencies…**) or in your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/retrace-sdk/retrace-ios.git", from: "0.1.0"),
]
```

## Quick Start

```swift
import Retrace
import SwiftUI

// 1. Install on startup (iOS 13+, includes PrivacyInfo.xcprivacy)
try Retrace.install(config: RetraceConfig(idleFps: 2, activeFps: 10))

// 2. Redact sensitive UI in native Rust RAM before disk
TextField("Card Number", text: $cardNumber)
    .retraceMask()

// 3. Export 26 KB MP4 & send via Mail or iOS Share Sheet (zero backend required!)
let replay = try await Retrace.exportMp4(maxDurationMs: 30_000)
if let mailVC = RetraceDelivery.makeMailComposer(to: ["bugs@yourapp.com"], replay: replay) {
    viewController.present(mailVC, animated: true)
} else {
    RetraceDelivery.presentShareSheet(from: viewController, replay: replay)
}
```

## Source & Supply-Chain Verification

- Main source repository (Rust core + Android + iOS + CI): **[retrace-sdk/retrace](https://github.com/retrace-sdk/retrace)**
- Verify the SLSA Build Provenance of `RetraceFFI.xcframework.zip`:
  ```bash
  gh attestation verify RetraceFFI-v0.1.0.xcframework.zip --owner retrace-sdk
  ```
