# KOSyncBLEProxy design

An Android app that lets ereaders without internet sync KOReader reading
progress with a kosync server, by relaying requests over BLE. The wire
protocol is in [protocol.md](protocol.md); this file records the decisions
around it.

## Repository

| Path | What |
|---|---|
| `android/core/` | Pure Kotlin (JVM) library: framing, messages, kosync HTTP client, proxy engine, offline queue logic. Built test-first. |
| `android/app/` | Android app: BLE GATT server, foreground service, Room storage, Compose UI. Thin glue around `core`. |
| `tools/reader-client/` | Python (bleak) reference reader for testing the app from a laptop; also a reference for reader authors. |
| `docs/` | Protocol spec and this file. |
| `koreader-plugin/` | KOReader plugin. Reaches the phone through a pluggable Bluetooth backend; the first is kindle-hid-passthrough's GATT link. |
| Kindle BLE daemon | Separate repo. |

## Readers

- First: Kindle Paperwhite 10th gen (PW4), jailbroken, KOReader plugin plus a
  BLE daemon. The PW4's stock Broadcom BSA stack has no usable GATT API; the
  [kindle-hid-passthrough](https://github.com/zampierilucas/kindle-hid-passthrough)
  project replaces it with a userspace stack (Google Bumble) and has shown BLE
  **central** working on the PW4. Kindle peripheral mode is unproven, which is
  why the phone is the peripheral.
- Later: ESP32-based readers, same protocol.

Notes for the daemon author:
- Bumble's pairing delegate in kindle-hid-passthrough auto-accepts. The phone
  side shows Android's own pairing prompt, and the app adds an allowlist.
- PW4 (Cortex-A9) needs `GLIBC_TUNABLES=glibc.cpu.hwcap_mask=0x40` for the
  Nuitka build.
- Stock Kindle Bluetooth (Audible audio) is unavailable while the daemon owns
  the radio.
- The PW4 chip is likely Bluetooth 4.1 (27-byte link-layer packets, no data
  length extension). Messages are small, so this does not matter.

## Proxy behaviour

- One kosync account, held by the phone (username and MD5 of the password).
  The phone adds `x-auth-user` / `x-auth-key`; readers never see credentials.
- Any server URL, HTTP or HTTPS. System trust store, plus an opt-in setting to
  trust user-installed CAs (for self-signed servers). No pinning.
- `device` gets the suffix ` (via BLE proxy)`; `device_id` is untouched,
  because KOReader compares it to recognise its own progress.
- Offline (network failure, or HTTP 502/503/504 from a gateway): `put_progress` is queued (latest per document), persisted, never
  expires, and is reported to the reader as `ok`. `get_progress` returns
  `offline`; there is no read cache, to avoid serving stale progress.
- Flush triggers: network becomes available, manual flush, and a
  `get_progress` for a document with a queued write.
- Conflict check on flush: the proxy remembers, per document, the last
  progress it saw from the server (the **baseline**, updated on every
  successful GET or PUT). Before flushing, it GETs the server's progress; if it
  differs from the baseline, the queued write is dropped and logged. With no
  baseline, the write is flushed.

## KOReader plugin

- Layers: backend (one per Bluetooth stack) → proxy client → operations → UI.
  A backend opens an encrypted GATT link and may also pair, list and forget
  phones. The menu hides whatever a backend doesn't support. The first
  available backend is used.
- One session per operation: open, `hello`, requests, close. Nothing stays
  connected between operations, so the radio is free for HID devices.
- Operations run as coroutines stepped by `UIManager:scheduleIn`, so KOReader
  stays responsive and the user can cancel.
- Manual only in v1: push checks the server first and asks before overwriting
  a different device that is further ahead. Pull always asks before moving.
- Document key: its own setting, defaulting to kosync's checksum method, so
  keys match other devices and another service's keys can be added later.
- Bonds for kindle-hid-passthrough are managed by `/gatt-link/peers` and
  `/gatt-link/remove` on the daemon's API. Phone names are labels kept by
  the plugin.

## Security

- All characteristics require an encrypted, bonded link (LE Secure
  Connections).
- In-app allowlist: the first `hello` from an unknown bonded reader posts a
  notification asking the user to allow it. Readers can be revoked in the UI.
  Identity is the bonded device's identity address.

## Android app

- Kotlin, Jetpack Compose, minSdk 31, targetSdk 35, compileSdk 36.
- Platform BLE APIs (`BluetoothGattServer`, `BluetoothLeAdvertiser`), OkHttp,
  DataStore (settings), Room (queue, baselines, allowlist, activity log).
- Foreground service of type `connectedDevice` runs the GATT server and
  advertising while enabled. Opt-in start on boot. Companion Device Manager is
  out of scope (it would need the reader to advertise).
- Sideloaded APK; no Play Store work.

UI:
- Settings: server URL, username, password, trust user CAs, start on boot,
  test connection (`/healthcheck` and `/users/auth`), register account
  (`/users/create`).
- Status: service on/off, connected readers, allowlist (allow / revoke),
  pending queue (flush, clear).
- Activity log: last ~500 proxied operations, persisted. Never logs
  credentials.

## Testing

- `core` is built test-first on the JVM: framing and reassembly, message
  codec, kosync client against OkHttp MockWebServer, proxy engine and queue
  logic against in-memory stores.
- The BLE and Android layers stay thin and are tested by hand with the Python
  reference reader.
