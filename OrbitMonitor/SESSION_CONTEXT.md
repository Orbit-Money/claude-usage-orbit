# OrbitMonitor — Session Context (April 2, 2026 — Session 2)

## Project Overview
macOS menu bar app monitoring API/cloud spending. Native SwiftUI + AppKit. Supports Anthropic Admin API, Claude Code quota (OAuth), DataForSEO, DigitalOcean, and OpenAI. Desktop companion to Orbit iOS app (28K+ users).

**Branch:** `feature/claude-quota-tracking`
**Xcode project:** `~/Desktop/OrbitMonitor/OrbitMonitor/`
**Project type:** Uses `PBXFileSystemSynchronizedRootGroup` — Xcode auto-discovers files, no manual Add File needed.
**Data paths:** `~/.orbit/settings.json`, `~/.orbit/connections.json`, `~/.orbit/claude-quota-history.json`
**Asset catalog:** `~/Desktop/OrbitMonitor/OrbitMonitor/Assets.xcassets/`

**CRITICAL PATH NOTE:** Source files live at `~/Desktop/OrbitMonitor/OrbitMonitor/OrbitMonitor/{Models,Services,Views}/` (triple-nested). Tars must extract to `~/Desktop/` to land files correctly. Files at `~/Desktop/OrbitMonitor/OrbitMonitor/{Services,Views}/` are WRONG LEVEL and cause duplicate build errors. The `orbit-test-server` folder with `node_modules` must NOT be inside the Xcode project folder — it causes hundreds of resource conflicts. It lives at `~/Desktop/orbit-test-server/`.

**Test server:** Railway project "API monitor test" at `https://api-monitor-test-production.up.railway.app` — deployed from `~/Desktop/orbit-test-server/`. CLI linked.

**Orbit Deals:** Railway project "orbit-deals" — SEPARATE project, do NOT deploy to it from the test server folder. Was accidentally overwritten once and rolled back.

## Architecture

### Files (~27 Swift files)
```
OrbitMonitor/
├── OrbitMonitorApp.swift          — App delegate, NSPanel, status item, inits FeatureGate + QuotaNotificationService
├── Info.plist
├── Models/
│   ├── Models.swift               — Connection, CostSnapshot, ModelCost, DailySpend, AppSettings
│   ├── ClaudeQuota.swift          — QuotaHistoryEntry, ClaudeQuotaSnapshot, QuotaTier
│   ├── ProviderDescriptor.swift   — ProviderDescriptor, ProviderRegistry
│   └── ExportPayload.swift        — ExportPayload, ExportedConnection, ExportedClaudeQuota, ExportEnvelope
├── Services/
│   ├── AppStore.swift             — @MainActor, CRUD, refresh (gated by FeatureGate)
│   ├── AnthropicClient.swift      — Anthropic Admin API
│   ├── DataForSEOClient.swift     — DataForSEO (inline, class unused)
│   ├── ClaudeQuotaService.swift   — Quota polling, history
│   ├── ClaudeOAuthService.swift   — OAuth flow
│   ├── KeychainManager.swift      — Secure storage, biometric
│   ├── PollingEngine.swift        — Scheduled refresh timers
│   ├── EncryptedExportService.swift — AES-256-GCM file export
│   ├── OrbitAccountService.swift  — Dual auth (login + activation key), entitlement checks
│   ├── SyncService.swift          — Encrypted push/pull, dev mode, round-trip test
│   ├── FeatureGate.swift          — Remote config fetch, Keychain-signed entitlement, trial tracking
│   └── QuotaNotificationService.swift — Desktop notifications for quota thresholds
└── Views/
    ├── MainDashboardView.swift    — Dashboard (spend/balance + connection cards wrapped with ProGateView)
    ├── AddConnectionView.swift    — Add provider (gated by FeatureGate)
    ├── ConnectionCardView.swift   — Provider card
    ├── StatsView.swift            — Charts/stats (chart section wrapped with ProGateView)
    ├── SettingsView.swift         — Tabs: General, Account, Notifications
    └── Components/
        ├── ClaudeQuotaCardView.swift  — Quota card with notification bell icon
        ├── BalanceModalView.swift
        ├── ProGateView.swift      — Reusable blur/upgrade wrapper
        └── ExportView.swift       — Manual export sheet (unused for now)
```

## What Was Built in Session 2

### 1. Encrypted Data Export System
- `ExportPayload.swift` — Display-only data model. API keys NEVER leave Keychain.
- `EncryptedExportService.swift` — AES-256-GCM, PBKDF2-SHA256 (600K iterations), random salt+IV per export, 24h expiry.

### 2. Cloud Sync (Tested End-to-End)
- `OrbitAccountService.swift` — Dual auth paths, device token in Keychain.
- `SyncService.swift` — Encrypted push/pull with dev mode for testing.
- Railway test server confirmed: 2049 bytes encrypted, server sees only random hex noise, API keys completely absent.
- Dev test card in Settings → Account tab (`#if DEBUG` only).

### 3. Remote Feature Gating
- `FeatureGate.swift` — Fetches `GET /v1/config` on launch, caches in Keychain.
- Tiers: `"free"`, `"trial:7"` (any number of days), `"pro"`.
- Anti-tamper: Keychain (not UserDefaults), HMAC-signed with hardware UUID, 7-day TTL, obfuscated keys.
- Trial starts when feature first accessed after being set to `"trial:N"`. Existing users get fresh trial from switch date.
- **To gate a feature:** edit `featureConfig` in `~/Desktop/orbit-test-server/index.js`, `railway up`. No app update needed.

### 4. Functional Gates
- `AppStore.refreshAllConnections()` — skips if `.apiMonitoring` gated
- `SyncService.pushIfNeeded()` — skips if `.cloudSync` gated
- `AddConnectionView` — shows blurred provider list + upgrade prompt if gated

### 5. Visual Gates (ProGateView)
- Wraps: spend/balance cards (`.apiMonitoring`), connection cards (`.apiMonitoring`), stats charts (`.advancedStats`)
- States: unlocked (passthrough), trialActive (blue banner), trialExpired/proRequired (blur + lock + upgrade button)
- Claude quota card: always free, never wrapped

### 6. Claude Code Quota Notifications
- `QuotaNotificationService.swift` — Observes quota via Combine.
- 3 meters × 5 thresholds (50/70/80/90/100%). Defaults: 80% + 100% on.
- Polling gap: only fires highest crossed. Reset: detected when % drops >20 points.
- Claude logo attached as notification thumbnail.

### 7. Notification UX
- Bell icon on Claude quota dashboard card — green if enabled, red slash if denied, click opens System Settings.
- Settings → Notifications: permission banner (red/orange) at top, Claude Code Usage section with explanation + threshold toggles, future alerts marked "Coming soon".

### 8. Settings Tabs
- General (all existing), Account (login/activation/sync/devices/dev test), Notifications (quota thresholds + permission status).

## Server Config Reference

**Current config (everything free):**
```json
{
  "claudeQuota": "free",
  "apiMonitoring": "free",
  "cloudSync": "free",
  "pushAlerts": "free",
  "spendAlerts": "free",
  "multiDevice": "free",
  "advancedStats": "free"
}
```

**Example gated config:**
```json
{
  "claudeQuota": "free",
  "apiMonitoring": "trial:7",
  "cloudSync": "pro",
  "pushAlerts": "pro",
  "spendAlerts": "pro",
  "multiDevice": "pro",
  "advancedStats": "trial:14"
}
```

## Pending / Next Session

### Immediate
1. **Test notifications end-to-end** — need quota to cross a threshold during polling
2. **Wire sync into PollingEngine** — add `SyncService.shared.pushIfNeeded()` after each refresh

### Near-term
3. **Balance/spend notification service** — placeholder UI exists, service not built
4. **Real server** — Postgres, proper auth (currently Supabase, may migrate), payment webhooks
5. **iOS consumer** — ExportPayload compiles on iOS, need decrypt + display integration
6. **Subscription provider** — Paddle vs LemonSqueezy vs Stripe (undecided)

### Backlog
7. **ProGateView visual polish** — refine blur/upgrade UI before public release
8. **Remove manual export from Account tab** — user said not needed
9. **Notarisation & packaging** — Developer ID, DMG, auto-update
10. **Gemini integration** — service account JSON + Cloud Monitoring API
11. **Vercel, ElevenLabs** — future providers

## Security Summary
- API keys: Keychain only, never serialised, never in sync payload
- Sync encryption: AES-256-GCM, key never leaves device, server is zero-knowledge
- Entitlement cache: Keychain + HMAC-SHA256 + hardware UUID binding
- Config: server-controlled, cached locally, fails closed to defaults
- Trial dates: Keychain with hashed key names
- Network: ephemeral URLSession, no disk cache for sensitive data
