# Orbit Sync & Export — Integration Guide

## New Files (6)

```
OrbitMonitor/
├── Models/
│   └── ExportPayload.swift           — ExportPayload, ExportedConnection, ExportEnvelope
├── Services/
│   ├── EncryptedExportService.swift   — PBKDF2 + AES-256-GCM encrypt/decrypt, file I/O (offline export)
│   ├── OrbitAccountService.swift      — Account login + activation key auth, entitlement checks
│   └── SyncService.swift             — Encrypted sync push/pull via Orbit API
└── Views/
    └── ExportView.swift              — Passphrase entry sheet, share sheet (offline fallback)
```

Also see: `SYNC_API_CONTRACT.md` — full server endpoint specification, DB schema, deployment notes.

Since the project uses `PBXFileSystemSynchronizedRootGroup`, Xcode will auto-discover these files — just drop them into the matching directories.

## Wiring Into Existing Code

### 1. Add Orbit account section to SettingsView.swift

Add above the existing security card — this is the primary new UI surface:

```swift
// Near the top of SettingsView:
@ObservedObject private var accountService = OrbitAccountService.shared
@ObservedObject private var syncService = SyncService.shared
@State private var showAccountSheet = false

// In the body VStack, before securityCard:
orbitAccountCard
```

The account card shows one of three states:
- Not connected → "Connect to Orbit" with two options (Sign in / Activation key)
- Connected, free → Shows account status, "Upgrade to Pro" link
- Connected, Pro → Shows sync status, last sync time, linked devices

### 2. Hook sync into PollingEngine

In `PollingEngine.swift`, after the refresh cycle completes and `saveConnsToDisk()` is called:

```swift
// After saving connections to disk:
Task {
    await SyncService.shared.pushIfNeeded(
        store: store,
        quotaService: ClaudeQuotaService.shared
    )
    await OrbitAccountService.shared.checkEntitlementIfNeeded()
}
```

### 3. Add export button to SettingsView.swift (offline fallback)

In `SettingsView.swift`, add a state variable and button. Find the existing settings content and add:

```swift
// Near the top of SettingsView, add:
@State private var showExport = false

// In the body, add a section (e.g. after the "Hide inactive" toggle):
Divider()
    .padding(.vertical, 4)

Button {
    showExport = true
} label: {
    HStack(spacing: 6) {
        Image(systemName: "lock.doc.fill")
            .font(.system(size: 11))
        Text("Export to Orbit iOS")
            .font(.system(size: 12))
        Spacer()
        Image(systemName: "chevron.right")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
    }
}
.buttonStyle(.plain)
.sheet(isPresented: $showExport) {
    ExportView()
        .environmentObject(store)
}
```

### 2. Add cleanup on app launch in OrbitMonitorApp.swift

In the app delegate or wherever the app initialises, add:

```swift
// Clean up old export files (>48 hours) on launch
EncryptedExportService.cleanupOldExports()
```

### 4. Framework imports

Both new service files need these frameworks which are already available in macOS 13+:
- `CryptoKit` — AES-256-GCM encryption
- `CommonCrypto` — PBKDF2 key derivation (already linked via Security framework)
- `AuthenticationServices` — Sign in with Apple (for OrbitAccountService)

No new SPM packages needed.

## Security Summary

| Property | Implementation |
|----------|---------------|
| **Key derivation** | PBKDF2-SHA256, 600K iterations (OWASP 2023 minimum) |
| **Encryption** | AES-256-GCM (authenticated encryption) |
| **Salt** | 32 bytes random per export |
| **IV/Nonce** | 12 bytes random per export (CryptoKit default) |
| **Integrity** | GCM authentication tag — rejects tampered files |
| **Expiry** | 24-hour TTL embedded in payload |
| **API keys** | Never serialised — only balances/spend/quota exported |
| **File permissions** | 0o600 (owner read/write only) |
| **Passphrase** | Wiped from UI state after key derivation |
| **Audit** | All export/import events logged to ~/.orbit/audit.log |
| **Cleanup** | Files >48h auto-deleted on app launch |

## What's Exported vs What's NOT

**Exported (display data only):**
- Credit balances per provider
- Spend summaries: today, 7d, 14d, 30d, daily average
- Top 5 models by cost per connection
- Low balance threshold + isLowBalance flag
- Claude Code quota percentages + reset times
- Display currency, provider IDs, connection labels

**Never exported:**
- API keys, tokens, passwords
- Keychain entries
- Daily spend history arrays
- Per-key/per-project breakdowns
- OAuth tokens or Claude CLI credentials
- Settings (biometric, refresh intervals, etc.)

## File Format (.orbitexport)

The on-disk file is JSON containing the `ExportEnvelope`:

```json
{
  "magic": "ORBIT_EXPORT_V1",
  "salt": "<base64 — 32 bytes>",
  "iv": "<base64 — 12 bytes>",
  "tag": "<base64 — 16 bytes>",
  "iterations": 600000,
  "ciphertext": "<base64>"
}
```

The iOS app:
1. Checks `magic` matches
2. Derives the same key from passphrase + salt + iterations
3. Decrypts with AES-GCM using iv + tag
4. If the GCM tag doesn't verify → "Wrong passphrase or tampered file"
5. Checks `expiresAt` → reject if expired
6. Checks `schemaVersion` → reject if newer than supported

## iOS Import Stub

The iOS Orbit app will need a matching decrypt implementation. Here's the minimal import code (uses the same CryptoKit + CommonCrypto APIs, which are available on iOS 13+):

```swift
// In the iOS app:
let payload = try EncryptedExportService.importPayload(from: fileURL, passphrase: userPassphrase)
// payload.connections → update dashboard cards
// payload.claudeQuota → update quota display
// payload.isExpired → already checked, but good to double-check
```

The `ExportPayload.swift` and `EncryptedExportService.swift` files are designed to compile on both macOS and iOS — share them via a shared framework or just copy them into the iOS target.

## Custom UTI Registration (Future)

To let iOS open `.orbitexport` files via the share sheet, register a custom UTI in the iOS app's Info.plist:

```xml
<key>UTImportedTypeDeclarations</key>
<array>
    <dict>
        <key>UTTypeIdentifier</key>
        <string>io.orbitmoney.export</string>
        <key>UTTypeDescription</key>
        <string>Orbit Encrypted Export</string>
        <key>UTTypeConformsTo</key>
        <array><string>public.data</string></array>
        <key>UTTypeTagSpecification</key>
        <dict>
            <key>public.filename-extension</key>
            <array><string>orbitexport</string></array>
        </dict>
    </dict>
</array>
```
