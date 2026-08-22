# Orbit Sync API — Contract Specification

## Overview

Lightweight REST API powering sync between OrbitMonitor (macOS/Windows/Linux) and Orbit clients (iOS, web, Android). Deployable on Railway or DigitalOcean droplet.

The server is **zero-knowledge** — it stores encrypted blobs it cannot read. Decryption happens client-side only.

---

## Authentication

Two auth methods, both producing the same `device_token` for subsequent calls:

### Method 1: Account login
User has an Orbit account (email/password or Sign in with Apple).

### Method 2: Activation key
User generates a short-lived key from an already-authenticated client (iOS app, web dashboard). Types it into the desktop app. No email/password ever enters the desktop app.

---

## Endpoints

### Auth

#### `POST /v1/auth/login`
Direct account login. Used by clients where the user is comfortable entering credentials (iOS, web, optionally desktop).

```
Request:
{
  "email": "user@example.com",
  "password": "...",
  "device_name": "Sam's MacBook Pro",    // Host.current().localizedName
  "device_platform": "macos"             // macos | windows | linux | ios | android | web
}

Response 200:
{
  "device_token": "odt_abc123...",       // Long-lived, stored in Keychain
  "device_id": "dev_xyz789",             // For device management UI
  "user_id": "usr_456",
  "has_pro": true,
  "pro_expires_at": "2026-05-02T00:00:00Z",
  "sync_encryption_salt": "base64...",   // Account-level salt for key derivation
  "created": true                        // true if this is a new device registration
}

Response 401:
{ "error": "invalid_credentials" }
```

#### `POST /v1/auth/apple`
Sign in with Apple. Desktop sends the Apple identity token from ASAuthorizationAppleIDCredential.

```
Request:
{
  "identity_token": "eyJ...",            // Apple JWT
  "device_name": "Sam's MacBook Pro",
  "device_platform": "macos"
}

Response: same shape as /v1/auth/login
```

#### `POST /v1/auth/activate/generate`
Generate an activation key. Called by an already-authenticated client (iOS app, web). Requires Bearer device_token.

```
Headers: Authorization: Bearer odt_abc123...

Response 200:
{
  "activation_key": "ORBIT-8X4K-2M9P",  // 10 chars, easy to type, case-insensitive
  "expires_at": "2026-04-02T14:35:00Z",  // 5-minute TTL
  "user_id": "usr_456"
}
```

#### `POST /v1/auth/activate/redeem`
Redeem an activation key. Called by the desktop app. No auth required (the key IS the auth for this one call).

```
Request:
{
  "activation_key": "ORBIT-8X4K-2M9P",
  "device_name": "Sam's MacBook Pro",
  "device_platform": "macos"
}

Response 200:
{
  "device_token": "odt_def456...",
  "device_id": "dev_abc012",
  "user_id": "usr_456",
  "has_pro": true,
  "pro_expires_at": "2026-05-02T00:00:00Z",
  "sync_encryption_salt": "base64..."
}

Response 400:
{ "error": "key_expired" }         // TTL passed
{ "error": "key_invalid" }         // Not found or already redeemed
```

#### `POST /v1/auth/logout`
Revoke a device token. Requires Bearer device_token.

```
Headers: Authorization: Bearer odt_abc123...
Response 200: { "revoked": true }
```

---

### Entitlements

#### `GET /v1/entitlement`
Check current subscription status. Called once per 24h by the desktop app during the existing polling cycle. Requires Bearer device_token.

```
Headers: Authorization: Bearer odt_abc123...

Response 200:
{
  "has_pro": true,
  "pro_source": "app_store",            // app_store | lemonsqueezy | play_store
  "pro_expires_at": "2026-05-02T00:00:00Z",
  "grace_period": false,                // true if payment failed but within 7-day grace
  "devices": [                          // For device management UI
    { "id": "dev_xyz789", "name": "Sam's MacBook Pro", "platform": "macos", "last_sync": "2026-04-02T12:00:00Z" },
    { "id": "dev_abc012", "name": "Sam's iPhone", "platform": "ios", "last_sync": "2026-04-02T11:30:00Z" }
  ],
  "device_limit": 5                     // Max devices per account
}
```

---

### Sync

#### `PUT /v1/sync`
Push an encrypted snapshot. Called by the desktop app after each polling refresh. Requires Bearer device_token + active Pro subscription.

```
Headers:
  Authorization: Bearer odt_abc123...
  Content-Type: application/octet-stream

Body: raw encrypted bytes (the ExportEnvelope JSON, typically 2-5 KB)

Response 200:
{
  "stored": true,
  "bytes": 3421,
  "updated_at": "2026-04-02T14:30:00Z"
}

Response 403:
{ "error": "pro_required" }

Response 413:
{ "error": "payload_too_large", "max_bytes": 524288 }   // 512 KB limit
```

#### `GET /v1/sync`
Pull the latest encrypted snapshot. Called by iOS, web, or any consumer. Requires Bearer device_token.

```
Headers: Authorization: Bearer odt_abc123...

Response 200:
  Content-Type: application/octet-stream
  X-Orbit-Updated-At: 2026-04-02T14:30:00Z
  X-Orbit-Source-Device: dev_xyz789

  Body: raw encrypted bytes

Response 304: (If-None-Match / ETag supported for efficiency)

Response 404:
{ "error": "no_sync_data" }              // No desktop has pushed yet
```

---

### Webhook Receivers

These receive subscription lifecycle events and update the entitlement record.

#### `POST /v1/webhooks/lemonsqueezy`
LemonSqueezy signature-verified webhook. Events: subscription_created, subscription_updated, subscription_payment_success, subscription_payment_failed, subscription_expired, subscription_cancelled.

#### `POST /v1/webhooks/appstore`
App Store Server Notifications v2. Events: DID_RENEW, DID_FAIL_TO_RENEW, EXPIRED, REFUND, REVOKE.

Both update the same `entitlements` table — `has_pro` is true if ANY source is active.

---

## Data Model (Postgres)

```sql
-- Users (from Orbit iOS, or created via direct signup)
CREATE TABLE users (
  id          TEXT PRIMARY KEY,             -- usr_xxxx
  email       TEXT UNIQUE,                  -- nullable for Apple Sign-In relay
  apple_sub   TEXT UNIQUE,                  -- Apple's stable user identifier
  sync_salt   BYTEA NOT NULL,              -- 32-byte random, generated on account creation
  created_at  TIMESTAMPTZ DEFAULT now()
);

-- Devices (one per app installation)
CREATE TABLE devices (
  id          TEXT PRIMARY KEY,             -- dev_xxxx
  user_id     TEXT REFERENCES users(id),
  token_hash  TEXT UNIQUE NOT NULL,         -- SHA-256 of device_token (we never store raw tokens)
  name        TEXT,
  platform    TEXT,                         -- macos | windows | linux | ios | android | web
  last_seen   TIMESTAMPTZ DEFAULT now(),
  revoked     BOOLEAN DEFAULT false,
  created_at  TIMESTAMPTZ DEFAULT now()
);

-- Entitlements (subscription status, updated by webhooks)
CREATE TABLE entitlements (
  user_id       TEXT PRIMARY KEY REFERENCES users(id),
  has_pro       BOOLEAN DEFAULT false,
  source        TEXT,                       -- app_store | lemonsqueezy | play_store
  external_id   TEXT,                       -- subscription ID in the payment provider
  expires_at    TIMESTAMPTZ,
  grace_until   TIMESTAMPTZ,               -- 7 days after payment failure
  updated_at    TIMESTAMPTZ DEFAULT now()
);

-- Sync blobs (one per user, overwritten on each push)
CREATE TABLE sync_data (
  user_id       TEXT PRIMARY KEY REFERENCES users(id),
  data          BYTEA NOT NULL,             -- encrypted blob, max 512 KB
  source_device TEXT REFERENCES devices(id),
  etag          TEXT,                       -- SHA-256 of data, for conditional GETs
  updated_at    TIMESTAMPTZ DEFAULT now()
);

-- Activation keys (short-lived, one-time use)
CREATE TABLE activation_keys (
  key_hash    TEXT PRIMARY KEY,             -- SHA-256 of the key
  user_id     TEXT REFERENCES users(id),
  expires_at  TIMESTAMPTZ NOT NULL,
  redeemed    BOOLEAN DEFAULT false,
  created_at  TIMESTAMPTZ DEFAULT now()
);

-- Indices
CREATE INDEX idx_devices_user ON devices(user_id) WHERE NOT revoked;
CREATE INDEX idx_activation_expires ON activation_keys(expires_at) WHERE NOT redeemed;
```

---

## Security Properties

| Layer | Implementation |
|-------|---------------|
| Transport | HTTPS/TLS 1.3 only |
| Device auth | Bearer token, SHA-256 hashed in DB (raw token never stored) |
| Activation keys | SHA-256 hashed in DB, 5-min TTL, single-use |
| Passwords | bcrypt/argon2id, never stored plaintext |
| Sync payload | AES-256-GCM encrypted client-side, server stores opaque bytes |
| Encryption key | PBKDF2-SHA256 derived from user password + account salt, never transmitted |
| Webhook verify | HMAC signature validation (LemonSqueezy) / signed JWS (App Store) |
| Rate limiting | 60 req/min per device token, 5 req/min on auth endpoints |
| Device limit | 5 devices per account (configurable) |

---

## Encryption Key Derivation

The sync encryption key must be available on every device without the server knowing it. Two approaches depending on auth method:

**Account login path**: The user's password is available locally. Derive the encryption key as `PBKDF2(password, account_salt, 600000)`. The account salt is returned by the auth endpoints and stored locally. Password changes require re-encrypting the sync blob (triggered by a password change webhook or the next desktop push).

**Activation key path**: The user never enters their password on the desktop. Options:
1. During activation key generation, the iOS/web app includes a key-encryption-key (KEK) in the response, encrypted with the activation key itself. The desktop decrypts the KEK and stores it in Keychain. This is a one-time secure transfer.
2. Prompt the user for a separate "sync passphrase" during activation. Simpler but one more thing to remember.

Option 1 is recommended — zero extra friction for the user.

---

## Deployment

Lightweight enough for Railway free tier or a $6/mo DigitalOcean droplet:
- **Runtime**: Node.js (Express/Fastify) or Python (FastAPI)
- **Database**: Railway Postgres or DO managed Postgres ($15/mo) or SQLite for <1K users
- **Estimated load at 5K Pro users**: ~30K sync pushes/day, ~60K sync pulls/day, ~5K entitlement checks/day
- **Storage**: ~10 MB total (5K × 2 KB blobs)
