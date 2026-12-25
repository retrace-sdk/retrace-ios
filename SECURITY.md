# Security Policy

Security and user privacy are foundational to **Retrace**. Because Retrace captures in-app UI frames for crash and bug diagnostics, every layer is engineered around **Zero-Network isolation**, **Privacy-by-Default**, **Fail-Closed redaction**, and **verifiable supply-chain integrity**.

---

## Security & Privacy Guarantees

### 1. Zero-Network & Zero-Telemetry Architecture
- Retrace contains **zero networking code** and **zero third-party telemetry**.
- Android `:retrace` declares **no permissions** in `AndroidManifest.xml` (verified automatically on every PR in CI — no `INTERNET`, `RECORD_AUDIO`, or `SYSTEM_ALERT_WINDOW`).
- iOS `Retrace` ships an official `PrivacyInfo.xcprivacy` manifest declaring `NSPrivacyTracking = false` and `NSPrivacyCollectedDataTypes = []`.
- All replay data stays strictly inside app-private, non-backed-up local storage:
  - Android: `context.noBackupFilesDir/retrace_ring` (`0600` files)
  - iOS: `Application Support/retrace_ring` (`isExcludedFromBackup = true`, `FileProtectionType.completeUntilFirstUserAuthentication`, `0600` files)
- The host app has 100% control over when, how, and with what user consent an exported `.mp4` or `.webp` leaves the device.

### 2. Anti-Spyware / Foreground-Only Scope
- Retrace can **only** capture the host application's own foreground window (`Activity` on Android, active `UIWindow` on iOS).
- It never uses `MediaProjection`, `AccessibilityService`, or system-wide `ReplayKit` broadcasts, and cannot capture other applications, the OS lock screen, or background activity.
- On Android, teams can optionally enable `RetraceConfig(respectFlagSecure = true)` to skip capture completely on windows flagged with `WindowManager.LayoutParams.FLAG_SECURE` (banking, PIN keypads, DRM). By default (`respectFlagSecure = false`), Retrace still applies in-RAM PII masking while allowing apps that set `FLAG_SECURE` against external screenshot tools to record in-app crash replays.

### 3. In-RAM PII Redaction, Strict Privacy Mode & Fail-Closed Design
- Sensitive regions (`Modifier.retraceMask()`, `View.setRetraceMasked(true)`, SwiftUI `.retraceMask()`, `UIView.retraceMasked`, and password/email/credit-card/OTP inputs) are overwritten **inside native Rust RAM** before pixels ever touch `mmap` storage.
- Teams in regulated domains (Fintech, Healthcare, GDPR) can optionally enable **Strict Privacy Mode** (`RetraceConfig(maskAllText = true)` on Android / `RetraceConfig(maskAllText: true)` on iOS) to automatically mask all text & web views by default and selectively whitelist safe labels with `Modifier.retraceUnmask()` / `View.setRetraceUnmasked(true)` / SwiftUI `.retraceUnmask()` / `UIView.retraceUnmasked = true`.
- Malformed PII mask inputs (null mask pointers with non-zero count, `NaN`/`Inf`, or negative dimensions) **fail closed** by rejecting the frame instead of silently recording unredacted pixels.

### 4. Untrusted Replay File Hardening (`retrace-core` / `retrace-cli`)
- Every record in `.rtr` segments is CRC32-verified; truncated crash tails are cleanly ignored.
- Symlink segments are refused (`symlink_metadata` check) to prevent symlink attacks.
- Hard upper bounds protect against denial-of-service / OOM bombs on malformed `.rtr` files:
  - Max segment size: `64 MiB`
  - Max records per segment: `200,000`
  - Max uncompressed LZ4 record size: `32 MiB`
  - Max decoded frame dimensions: `4096 × 4096`

### 5. Supply-Chain & Binary Verification
- Official `.aar` and `RetraceFFI.xcframework.zip` releases are built exclusively in public GitHub Actions workflows and signed with **GitHub SLSA Build Provenance Attestations** (`actions/attest-build-provenance`).
- Verify any downloaded release artifact before adopting it:
  ```bash
  gh attestation verify retrace-android-vX.Y.Z.aar --owner retrace-sdk
  gh attestation verify RetraceFFI-vX.Y.Z.xcframework.zip --owner retrace-sdk
  ```
- Every PR runs `cargo clippy -- -D warnings`, adversarial security unit tests, `rustsec/audit-check` (CVE scan), Android zero-permission & 16 KB ELF verification, and Swift 6 strict concurrency checks.

---

## Reporting a Vulnerability

**Please do not open a public GitHub Issue for security vulnerabilities.**

1. Use **GitHub Private Vulnerability Reporting** under the repository's **Security → Advisories → Report a vulnerability** tab.
2. Include reproduction steps, affected platform/version, and potential impact.
3. Maintainers aim to acknowledge reports within **48 hours** and provide a fix timeline within **7 days**.

## Supported Versions

| Version | Supported |
| :--- | :---: |
| `0.1.x` (latest `main`) | ✅ |
