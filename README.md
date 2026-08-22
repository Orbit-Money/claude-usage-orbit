# Claude usage - Orbit

A small macOS menu bar app that shows how much of your Claude usage you have left,
and tells you before you run out.

Built for people who use Claude every day and would rather not discover their limit
by hitting it mid-task.

## What it does

- **Live usage meters** — session (5 hour) and weekly limits, with reset countdowns
- **Usage history** — daily, per-session and calendar heatmap views built from
  snapshots recorded on your Mac
- **Alerts** — get notified at 50%, 70%, 80%, 90% or 100%, per meter, with a
  built-in test button so you can confirm they actually reach your screen
- **Service status** — outages and incidents from status.claude.com

## What it does not do

No accounts. No subscriptions. No paid tier. No API keys, spend tracking, or
billing. Nothing is uploaded anywhere.

Your usage history is a JSON file in `~/.orbit-claude/` on your own machine.

## Privacy

The app talks to four endpoints, all of them Anthropic's:

| Endpoint | Why |
|---|---|
| `claude.ai/oauth/authorize` | Sign in |
| `console.anthropic.com/v1/oauth/token` | Token exchange and refresh |
| `api.anthropic.com/api/oauth/usage` | Read your usage percentages |
| `status.claude.com/history.atom` | Service status |

It reads usage totals only. It does not read your conversations, projects, or code.
Your OAuth token is stored in the macOS Keychain.

## Requirements

macOS 14.0 (Sonoma) or later.

## Relationship to Orbit Monitor

This is a stripped, free build of Orbit Monitor, which additionally tracks API
spend across Anthropic, OpenAI, DataForSEO and DigitalOcean. Everything relating
to API keys, costs, currencies, cloud sync, accounts and paid tiers has been
removed here — around 9,000 lines of it.

On first launch, if the original Orbit Monitor is installed, this app copies your
existing quota history across so your charts do not start from empty. It copies
rather than moves, so both apps can be installed at the same time without
touching each other's data.

## Development

```
open OrbitMonitor.xcodeproj
```

Files are auto-discovered via `PBXFileSystemSynchronizedRootGroup`, so adding a
Swift file needs no project changes.

Logging goes to the unified log rather than to disk:

```
log show --predicate 'subsystem == "io.orbitmoney.OrbitMonitorClaude"' --last 1h
```

### Before shipping

Two things are deliberately unfinished:

1. **Updates are not wired.** `SparkleUpdater` exists but is never instantiated,
   and `UpdateChecker.checkURL` is empty, so the app makes no update requests at
   all. The previous value pointed at the paid app's Railway test server, which a
   free app must not call. Publish an appcast and set `SUFeedURL` plus the
   updater wiring before release.
2. **The App ID is not registered.** `io.orbitmoney.OrbitMonitorClaude` needs a
   provisioning profile before it can be signed, notarized, or receive
   notification permission from macOS.
