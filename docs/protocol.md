# WalkingPad protocol, schema and session logic

*Harvested from `PRD.md` (deleted — it was a 2026-05-17 plan doc; this is the durable*
*reference half: the BLE protocol, the SQLite schema and the session-grouping rule).*

## 4. BLE Protocol — KingSmith WiLink

Reverse-engineered from `ph4r05/ph4-walkingpad`, cross-verified against `tim-oster/walkingpad` (Go, P1-confirmed) and `mcdax/walkingpad-controller`. Reference clones live at `/tmp/walkingpad-research/` during development.

### 4.1 Discovery & GATT

- **Advertised service UUID:** `0000fe00-0000-1000-8000-00805f9b34fb` (16-bit alias `0xFE00`).
- **Name match:** `name.lower().contains("walkingpad")`. KS Fit also accepts `KS-*`, `KINGSMITH*`, `ZP-*`, `DYNAMAX*`.
- **GATT characteristics** inside service `0xFE00`:
  - `0000fe01-…` — RX, notify-only (device → controller, status frames).
  - `0000fe02-…` — TX, **write-without-response** (controller → device, commands).
- **MTU:** default 23 bytes is sufficient. Frames are 6, 10, or 20 bytes. Do not request MTU exchange.

### 4.2 Frame format

**Controller → device (commands):**
```
[0xF7] [TYPE] [OP] [PARAM] [CRC] [0xFD]                 // 6-byte standard
[0xF7] [0xA6] [KEY] [STYPE] [V0] [V1] [V2] [0xAC] [CRC] [0xFD]   // 10-byte set_pref
```

**Device → controller (status):** 20 bytes, prefix `0xF8 0xA2`.

**CRC** (both directions): `sum(buf[1:-2]) & 0xFF` — sum of all bytes between the start byte (exclusive) and the checksum slot (exclusive). The device silently drops bad frames.

### 4.3 Commands

| Op | Bytes (hex) | Meaning |
|-|-|-|
| Poll status | `F7 A2 00 00 A2 FD` | Request current status frame. |
| Set speed | `F7 A2 01 N ?? FD` | N = speed × 10 (0–60 = 0.0–6.0 km/h). N=0 stops. |
| Switch mode | `F7 A2 02 M ?? FD` | M: 0=auto, 1=manual, 2=standby. |
| Start belt | `F7 A2 04 01 FF FD` | Begin walking in current mode. |
| Beep/ack | `F7 A2 03 07 AC FD` | Sent after connect; purpose unconfirmed but ph4 always sends it. |
| Set pref | `F7 A6 KEY STYPE V0 V1 V2 AC ?? FD` | 10 bytes. See pref keys below. |
| Last record | `F7 A7 AA FF 50 FD` | Request last-run record. Device replies with a single type-0xA7 status frame (see `ph4r05/ph4-walkingpad` `WalkingPadLastStatus`). |

**Pause** = `set speed 0`. No dedicated pause opcode. State machine tracks pause vs. stop client-side.

**Preference keys** (`0xA6` opcode):

| Key | Name | Encoding |
|-|-|-|
| 1 | TARGET | stype: 0=none/1=dist/2=cal/3=time; v0..v2 = 24-bit BE value |
| 3 | MAX_SPEED | speed × 10 as 24-bit BE |
| 4 | START_SPEED | speed × 10 as 24-bit BE (persists across power cycles) |
| 5 | START_INTEL | 0/1 — auto-start on foot-step detection |
| 6 | SENSITIVITY | 1=high, 2=medium, 3=low (auto mode) |
| 7 | DISPLAY | 7-bit bitmask of fields cycled on LED display |
| 8 | UNITS | 0=km, 1=miles |
| 9 | CHILD_LOCK | 0/1 |

### 4.4 Status frame (20 bytes, type `0xA2`)

| Offset | Size | Field | Notes |
|-|-|-|-|
| 0 | 1 | magic | `0xF8` |
| 1 | 1 | type | `0xA2` |
| 2 | 1 | belt_state | see below |
| 3 | 1 | speed | uint8, km/h × 10 |
| 4 | 1 | mode | 0=auto, 1=manual, 2=standby |
| 5..7 | 3 | time | uint24 BE, seconds |
| 8..10 | 3 | distance | uint24 BE, units of **10 m** (divide by 100 for km) |
| 11..13 | 3 | steps | uint24 BE |
| 14 | 1 | app_speed | last commanded speed (semantics fuzzy) |
| 15 | 1 | reserved | "unknown" — possibly HR on equipped models, **0 on P1** |
| 16 | 1 | button | physical remote — see Button values below |
| 17 | 1 | reserved | always 0x00 on observed P1 |
| 18 | 1 | CRC | `sum(buf[1:18]) & 0xFF` |
| 19 | 1 | terminator | `0xFD` |

> CRC offset corrected from the original ph4r05 docs (which listed offset 17). The verified scope is `sum(buf[1:len(buf)-2])`; on a 20-byte status frame that puts the CRC at offset 18.

**Belt state values (verified on user's P1, 2026-05-17):**

| Byte | State | Notes |
|-|-|-|
| `0x00` | STOPPED | idle; counters reset to 0 immediately on entry |
| `0x02` | ACTIVE | running; counters monotonic. **The only state called "ACTIVE".** |
| `0x04` | STOPPING | ~1-frame decel window; counters still hold the run total — **last chance** to capture session stats |
| `0x05` | STANDBY | belt powered down (preserved from ph4 docs; not yet verified on user's P1) |
| `0x07` | STARTING (1) | 3rd ramp frame; next frame is ACTIVE |
| `0x08` | STARTING (2) | middle ramp frame |
| `0x09` | STARTING (3) | first frame after start press |

> **Original ph4r05 table (stale).** The ph4r05 docs list `0x01=ACTIVE`, `0x02=PAUSED`, `0x09=STARTING` with no entries for `0x04 / 0x07 / 0x08`. On current P1 firmware byte `0x01` is never emitted, byte `0x02` is active (not paused), and start press cycles `0x09 → 0x08 → 0x07 → 0x02` over three seconds (matches the 3-2-1 countdown on the LED display). Stop press cycles `0x02 → 0x04 → 0x00`. The Go enum in `internal/ble/frames.go` reflects the verified mapping and exposes `IsStarting()` / `IsRunning()` helpers; `IsRunning()` is true for both `0x02` and `0x04` so the session manager doesn't lose the final decel sample.

**Button values:**

| Byte | Button | Notes |
|-|-|-|
| `0x00` | none | most common |
| `0x02` | up (+) | speed increase |
| `0x03` | power | start AND stop (single physical button on the P1 remote) |
| `0x04` | down (−) | speed decrease |

> Bit `0x80` of the button byte is a held-press modifier (observed empirically as `0x83` = power held). The decoder masks the high bit before assigning, so callers compare only against the table above. The raw byte is preserved at `Status.Raw[16]` for diagnostics.

### 4.5 Polling & rate limits

- **Maximum write rate ≈ 1.4 Hz.** Device drops frames if commands arrive faster. Enforce minimum 700 ms gap between any writes.
- **Default poll cadence:** 1 s (between ph4's 750 ms and tim-oster's 3 s — 1 s gives smooth menu-bar updates without stressing the firmware).
- **No protocol keep-alive.** The periodic status poll doubles as liveness probe.
- **Disconnect detection** via the `tinygo.org/x/bluetooth` adapter's disconnect callback.
- **Auto-reconnect strategy:** exponential backoff capped at 30 s; restart scan + connect cycle; resume the active session if reconnect happens within 60 s, else mark previous session ended.

### 4.6 P1-specific notes

- **Max speed 6.0 km/h** (hardcoded in tim-oster; matches P1 hardware).
- **No cadence in status frame.** Derive client-side from `(Δsteps / Δt) × 60`.
- **No calories from device.** Compute client-side using MET formula:
  ```
  kcal/min = MET(speed_kmh) × body_weight_kg × 0.0175
  ```
  with `MET ≈ 2.0 + 0.5 × (speed_kmh − 2.0)` for walking 2–6 km/h (rough but adequate). Body weight from config.
- **No heart rate, no inclination.**
- **macOS quirk:** the scanner must not pre-filter; we filter client-side by service UUID + name.

---

## 6. SQLite schema

Stored at `~/Library/Application Support/WalkingPad/db.sqlite`. WAL mode enabled.

```sql
-- v1
CREATE TABLE IF NOT EXISTS sessions (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  uuid            TEXT NOT NULL UNIQUE,           -- client-generated, stable across syncs
  started_at      TEXT NOT NULL,                  -- ISO-8601 UTC
  ended_at        TEXT,                           -- NULL while session is open
  duration_s      INTEGER NOT NULL DEFAULT 0,     -- total active seconds (excl. pauses > grace)
  distance_m      REAL    NOT NULL DEFAULT 0,
  steps           INTEGER NOT NULL DEFAULT 0,
  avg_speed_kmh   REAL    NOT NULL DEFAULT 0,
  max_speed_kmh   REAL    NOT NULL DEFAULT 0,
  kcal            REAL    NOT NULL DEFAULT 0,     -- computed client-side
  pause_count     INTEGER NOT NULL DEFAULT 0,
  synced_at       TEXT,                           -- NULL = pending Argo sync
  created_at      TEXT NOT NULL DEFAULT (datetime('now')),
  updated_at      TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX idx_sessions_started_at ON sessions(started_at DESC);
CREATE INDEX idx_sessions_unsynced ON sessions(synced_at) WHERE synced_at IS NULL;

CREATE TABLE IF NOT EXISTS samples (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id      INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  ts              TEXT NOT NULL,                  -- ISO-8601 UTC
  belt_state      INTEGER NOT NULL,               -- raw byte from frame
  speed_kmh       REAL    NOT NULL,
  distance_m      REAL    NOT NULL,               -- cumulative within this session
  steps           INTEGER NOT NULL,               -- cumulative within this session
  mode            INTEGER NOT NULL,
  button          INTEGER NOT NULL DEFAULT 0,
  raw_frame_hex   TEXT                            -- for debugging; optional
);
CREATE INDEX idx_samples_session ON samples(session_id, ts);

CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY);
```

**Aggregations of interest** (queries in `store/queries.go`):
- Today: sum/max over sessions where `date(started_at) = date('now', 'localtime')`.
- This week / month: same with date range.
- All-time totals.
- Most recent N sessions for history view.

---

## 7. Session-grouping logic

State machine in `session/manager.go`, fed by every status frame from BLE.

**Inputs per tick:** `belt_state`, `speed_kmh`, `distance_m`, `steps`, `wall_time`; on the first running frame of a session also the device time.

**Rules:**

1. **OPEN_SESSION** when belt enters ACTIVE (state=1) from STOPPED/STANDBY/STARTING and no session is open.
2. **EXTEND_SESSION** while belt is ACTIVE or PAUSED — keep accumulating samples; reset the "idle since" clock to `wall_time` whenever active.
3. **CLOSE_SESSION** when belt has been STOPPED/STANDBY continuously for `> session_gap_minutes` (default 15). Compute final stats from samples, write `ended_at`, mark `synced_at = NULL` (queues for Argo upload), emit log line.
4. **RESUMED_SESSION** when belt re-enters ACTIVE within the grace window → keep the existing session open; increment `pause_count`.

**Edge cases:**
- Daemon restart mid-session: on startup, look for the most recent unended session; if `started_at < 6h ago`, resume it; otherwise force-close with `ended_at = last_sample_ts`. A session that was closed and reopened keeps its stored totals and adds only the samples newer than the `ended_at` it had before the reopening (`daemon_meta`, key `reopened_end:<uuid>`).
- First running frame of a new or reopened session: the device counts from the start of the run, not from our session. The frame continues the run of the last stored sample when that sample was running, the frame's device time is at least the time since it (less 5 s), and distance and steps are at or above it. Then that sample is the baseline and the time since it counts as walked, so a link lost for longer than the reopening window books nothing twice. Otherwise distance, steps and time all come from the frame, so a session can hold more active time than lies between its `started_at` and `ended_at`. Samples store no device time, so the outcome is kept for a restart (`daemon_meta`, key `run_start:<uuid>`, replaced by each reopening).
- Distance/steps counters reset on the device when belt goes to STANDBY → trust device counters within a session, but on RESUMED_SESSION add the post-resume values to the pre-pause totals (we track `baseline_distance`, `baseline_steps` per resume).
- BLE drop mid-session: don't close immediately. Auto-reconnect for up to 60 s; if reconnect succeeds, RESUMED_SESSION; if not, treat the drop time as the effective stop and CLOSE_SESSION. Silence of more than 15 s counts as active time only when the device counters moved on across it (no reset, distance advanced); otherwise the active time ends at the last running frame.

---


## 8. HTTP API

Two listeners serve the same routes; both bind `127.0.0.1` and speak plain HTTP.

| Listener | Config | Auth |
|-|-|-|
| Local | `[daemon] http_port` (default `7706`) | Off by default. With `http_token` (env `KSWP_HTTP_TOKEN`) every route except `GET /health` needs `Authorization: Bearer <token>`. |
| Remote | `[daemon] remote_port` (default `0` = off, env `KSWP_REMOTE_PORT`) | Always. Every route, `GET /health` included, answers `401` without `Authorization: Bearer <remote token>`. |

The remote listener exists for the tailnet door: the mini's Caddy terminates TLS and forwards to `127.0.0.1:<remote_port>`. `/health` is guarded there because nothing on the remote path probes it unauthenticated (the local Kuma probe and `make verify` use the local listener, which is why it stays open). Tokens are compared in constant time and never logged.

**Browser requests (local listener).** The local listener answers `403`, before any handler, when `Host` is not `127.0.0.1:<http_port>` or `localhost:<http_port>`. It does the same for a non-`GET` request with an `Origin` header, or a `Sec-Fetch-Site` other than `none` or `same-origin`. A web page open in a same-machine browser reaches loopback too; the app, CLI and curl send neither header. The remote listener checks neither: its `Host` is the reverse proxy's and every route needs the token.

**Remote token.** `remote_token` (env `KSWP_REMOTE_TOKEN`) wins when set. Otherwise the daemon creates `<data dir>/remote-token` (32 random bytes as hex, mode `0600`) on first start with `remote_port` set and reuses it afterwards. `walkingpad token` prints it (creating it if needed).

### Endpoints

| Method & path | Body | Response | Notes |
|-|-|-|-|
| `GET /health` | — | `{"ok":true,"version":"…","sync":{"enabled":true,"last_success":"…","pending":0}}` | Unauthenticated. `sync.enabled` is false without an Argo token; `pending` counts closed sessions not yet uploaded; `last_success` is absent before the first upload. `ok` stays true either way. |
| `GET /status` | — | live status object (see below) | Last frame from BLE + current session summary. |
| `POST /start` | `{"speed_kmh":3.5}` (optional) | `{"ok":true}` | Switches to manual mode, starts the belt, **waits out the 3-2-1 ramp, then applies the speed** — the P1 drops set-speed sent while STOPPED/ramping and would settle at its stored START_SPEED pref otherwise, so the request blocks ~4-5 s. Idempotent: when the belt is already active or ramping, /start never re-sends the raw start frame (that halts a running P1) — it just waits for ACTIVE and sets speed (or no-ops if no speed given). |
| `POST /stop` | — | `{"ok":true}` | Sends `set_speed(0)` and answers `ok` only once a fresh frame shows the belt stopping or standing. See [How a stop holds](#how-a-stop-holds). |
| `POST /speed` | `{"speed_kmh":4.0}` | `{"ok":true}` | 0.5–6.0 inclusive; rounded to 0.1. Never starts the belt: unless it is active or ramping, and while a stop holds, it answers `409` with `belt is not running` and sends nothing. During the ramp it waits for ACTIVE, then sends the speed. Golden file: `contracts/fixtures/error-not-running.json`. |
| `POST /pref/start-speed` | `{"speed_kmh":2.0}` | `{"ok":true}` | Writes PREFS_START_SPEED. |
| `GET /sessions` | — | `{"sessions":[…]}` | Paginated: `?limit=` `?before=`. `limit` defaults to 50; values above 500 are clamped to 500; values below 1 return 400. |
| `GET /sessions/:uuid` | — | full session + samples | |
| `GET /summary?period=today\|week\|month\|all` | — | aggregates | For totals views. An unknown `period` returns 400; a database fault returns 500. |
| `GET /summary/days?from=YYYY-MM-DD&to=YYYY-MM-DD` | — | one total per calendar day | For the app's History chart. See below. |
| `GET /app/{file}` | — | the app's update feed | Remote listener only. `appcast.xml` or `WalkingPad-<build>.zip` from `~/.local/state/walkingpad/client/feed`; any other name is a 404 (`docs/app-install.md`). |
| `POST /sync/argo` | — | `{"synced":N,"failed":M}` | Manual trigger (otherwise every 60 s, and as soon as the live push sees a session close, before it reports `ended`). Any failed item makes the call fail with `500`; it stays queued for the next tick. |

### How a stop holds

One stop frame can get lost: a stalled link drops it, and the P1 ignores a set-speed before ACTIVE. So `POST /stop` holds for up to 30 s.

- **Sent again.** The host repeats the stop frame when a fresh frame still reads ACTIVE after a reconnect, after the 3-2-1 ramp, or two frames after the last stop frame. It repeats nothing on any other state and never sends a start frame.
- **Ends** when a fresh frame reads stopping, stopped or standby, on a new `/start` that is not refused, or after 30 s. For 8 s after a start frame, a standing belt does not count until the ramp has shown: the start may still be on its way.
- **Answers.** `200` once the belt is seen stopping or standing. `504` with `stop not confirmed, use the pad's remote` after 15 s; the stop still holds for the rest of its 30 s. `409` with `cancelled by a start` when a later `/start` replaced it. Without a link it holds and answers the same way, never `503`.
- **Other requests.** Every `/start` and `/speed` still in progress answers `409` with `cancelled by a stop` and sends nothing after it. A `/start` or `/speed` whose client has closed the connection sends no further frame, and such a `/start` does not end a stop.
- Golden files: `contracts/fixtures/error-stop-unconfirmed.json`, `error-stop-superseded.json`.

### Totals per day (`GET /summary/days`)

`from` and `to` are calendar dates (`YYYY-MM-DD`), both inclusive and both required; `to` before `from` or a range over 366 days is a 400. The answer holds one entry per day, oldest first, **including days without sessions** (all zeros), so a chart needs no gap filling:

```json
{"from":"2026-05-16","to":"2026-05-17","days":[
  {"date":"2026-05-16","sessions":0,"duration_s":0,"distance_m":0,"steps":0,"kcal":0},
  {"date":"2026-05-17","sessions":1,"duration_s":754,"distance_m":942,"steps":1450,"kcal":38.2}]}
```

- A day is a calendar day in the host's local time zone (`Config.Location`, default the host's), the same clock as `/summary?period=today`.
- A session counts whole on the day it **started**; one that crosses midnight is not split.
- Only closed sessions count, as in `/summary`.
- Golden files: `contracts/fixtures/summary-days.json`, `summary-days-empty.json`.

### Live status response shape

```json
{
  "connected": true,
  "belt_state": "stopped",
  "mode": "manual",
  "observed_at": "2026-05-17T13:24:11Z",
  "current_session": {
    "uuid": "5e4d3c2b-1a09-4f8e-9d7c-6b5a49382716",
    "started_at": "2026-05-17T13:22:11Z",
    "duration_s": 120,
    "distance_m": 70,
    "steps": 110,
    "kcal": 0,
    "avg_speed_kmh": 2.1,
    "max_speed_kmh": 4.5,
    "samples": []
  },
  "today": {
    "duration_s": 0,
    "distance_m": 0,
    "steps": 0,
    "kcal": 0
  },
  "device": {
    "name": "WalkingPad",
    "address": "00000000-0000-0000-0000-000000000001",
    "rssi": -61
  }
}
```

`current_session.samples` is always `[]` here: the host sends no per-second ring on `/status`. A session's samples are served by `GET /sessions/:uuid`.

After a connect, until the pad's first status frame arrives (about a second), `connected` is true and `belt_state` is `"unknown"`. `mode`, `speed_kmh` and `observed_at` are left out, because the previous connection's frame says nothing about the belt now. `/start` and `/speed` answer `503` and send nothing in that time, and also while the pad is not connected; `/stop` is accepted in both cases and holds. A state byte the host does not know reads `"unknown(<byte>)"` instead. Golden file: `contracts/fixtures/status-no-frame.json`.

`adapter_error` (string, omitted when empty) appears only while `connected` is false and the host's Bluetooth adapter is the reason: off, not authorized, or still powering on. It holds the CoreBluetooth cause, and the daemon keeps retrying the adapter without a restart.

`recording_error` (string, omitted when empty) says that a walk is not reaching the database: `"the disk is full"` or `"the database refuses writes"`; the cause is only in the log. It stays until a sample or a session close is written again, so a frame that stores nothing keeps it. The belt walks on. Golden file: `contracts/fixtures/status-not-recording.json`; `status-adapter-off.json` shows `adapter_error`.

## macOS Bluetooth permission and deployment


CoreBluetooth on macOS 11+ requires the calling process to be a bundled `.app` with `Info.plist` keys `NSBluetoothAlwaysUsageDescription` and `NSBluetoothPeripheralUsageDescription`. **A bare CLI binary placed anywhere on `$PATH` (`/opt/homebrew/bin`, `/usr/local/bin`, etc.) will be silently denied access — `Scan()` returns no devices and there is no error.** Verified in tim-oster's repo: their build pipeline wraps the Go binary in a `.app` bundle.

**Therefore: we do not install a bare binary at all.** The only install target is `/Applications/WalkingPad.app`. The Go binary lives at `Contents/MacOS/walkingpad` inside the bundle, and is invoked directly from there by the LaunchAgent. No symlinks to `$PATH`. Users who want a CLI from Terminal can alias to the bundled binary path themselves.

### Deployment

- `make install` builds `WalkingPad.app` via `scripts/build-app-bundle.sh`, copies it to `/Applications/`, and writes a LaunchAgent plist that invokes `/Applications/WalkingPad.app/Contents/MacOS/walkingpad`.
- First launch triggers the macOS Bluetooth-permission prompt. User must accept once.
- The `.app` is signed with Developer ID when the build machine has the certificate, ad-hoc otherwise (`AGENTS.md` Deploy → Signing); it is not notarised.

### Plist template (`Info.plist.tmpl`)

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>          <string>com.jkrumm.walkingpad</string>
  <key>CFBundleName</key>                <string>WalkingPad</string>
  <key>CFBundleExecutable</key>          <string>walkingpad</string>
  <key>CFBundleVersion</key>             <string>__VERSION__</string>
  <key>CFBundleShortVersionString</key>  <string>__VERSION__</string>
  <key>LSUIElement</key>                 <true/>   <!-- background-only, no Dock icon -->
  <key>LSMinimumSystemVersion</key>      <string>11.0</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
    <string>WalkingPad connects to your WalkingPad over Bluetooth to control the belt and record sessions.</string>
  <key>NSBluetoothPeripheralUsageDescription</key>
    <string>WalkingPad connects to your WalkingPad over Bluetooth to control the belt and record sessions.</string>
</dict>
</plist>
```

---

