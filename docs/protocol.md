# KOSync BLE Proxy Protocol — version 1

This protocol lets an ereader with no internet connection reach a
[kosync](https://github.com/koreader/koreader-sync-server) server through an
Android phone over Bluetooth Low Energy. The phone (the **proxy**) holds the
kosync account; the ereader (the **reader**) asks it to read and write reading
progress.

The key words MUST, SHOULD and MAY are used as in RFC 2119.

## 1. Roles and transport

| | Proxy (Android phone) | Reader (Kindle daemon, ESP32, …) |
|---|---|---|
| BLE role | Peripheral, GATT server | Central, GATT client |
| Advertises | Yes | No |

Several readers MAY be connected to one proxy at the same time. Each
connection is independent.

### 1.1 GATT layout

One primary service:

| Item | UUID | Properties | Permissions |
|---|---|---|---|
| Service | `d9abbe42-d24a-4cd7-9405-20cf4a89e102` | | |
| RX (reader → proxy) | `38b30876-2bfa-44c6-a1fe-2fc97fd66bbd` | Write (with response) | Encrypted write |
| TX (proxy → reader) | `3f49760c-18c6-4266-938e-619d1effe8d8` | Notify | Encrypted read |
| TX CCCD | `00002902-0000-1000-8000-00805f9b34fb` | | Encrypted read/write |

The proxy advertises the service UUID. Its address is a resolvable private
address that changes over time, so readers MUST find it by **service UUID**,
not by address (a bonded reader MAY also resolve it with the proxy's IRK).

### 1.2 Connection sequence

1. Reader scans for the service UUID and connects.
2. Reader SHOULD request an ATT MTU of 517 (the proxy accepts any value; the
   minimum is 23).
3. Reader pairs/bonds using **LE Secure Connections**. All characteristics
   require an encrypted link; a write before encryption fails with
   *Insufficient Authentication/Encryption*, which a reader MAY use as the
   trigger to start pairing. The first time, Android shows a pairing prompt on
   the phone that the user must accept.
4. Reader enables notifications on TX (writes `0x0001` to the CCCD).
5. Reader sends `hello` (§3.1). No other operation is allowed before it.

## 2. Framing

GATT values are small, so every JSON message is split into **chunks**. Each
GATT write to RX, and each notification on TX, carries exactly one chunk:

```
offset  size  field
0       2     msg_id   unsigned, big-endian
2       1     seq      chunk index within the message, starting at 0
3       1     flags    bit 0 = LAST (this is the final chunk); other bits 0
4       n     payload  bytes of the UTF-8 JSON message
```

- Chunk size is at most `ATT_MTU − 3` bytes, so the payload is at most
  `ATT_MTU − 7` bytes.
- `msg_id` is chosen by the sender, unique among its messages in flight on
  that connection (a wrapping counter is fine). Each direction has its own
  `msg_id` space.
- Chunks of one message MUST be sent in `seq` order. Chunks of different
  messages MAY be interleaved.
- A message is at most **4096 bytes** of JSON and at most 256 chunks.
- The receiver discards a message whose chunks arrive out of order, that
  exceeds the limits, or that is not complete within **10 seconds** of its
  first chunk. A discarded request gets no response; the reader's timeout
  (§4) handles it.
- The reader sends each chunk as a write *with* response and waits for the
  write acknowledgement before sending the next chunk. This is the flow
  control.

## 3. Messages

Messages are JSON objects in UTF-8. Unknown fields MUST be ignored, so later
minor additions stay compatible.

Every **request** has:

| Field | Type | |
|---|---|---|
| `id` | integer, 0 … 2³¹−1 | Chosen by the reader, echoed in the response |
| `op` | string | The operation |

Every **response** has:

| Field | Type | |
|---|---|---|
| `id` | integer | The request's `id` |
| `status` | string | See §3.6 |
| `http_status` | integer, optional | The kosync server's HTTP status, when one was received |
| `message` | string, optional | Human-readable detail, for logs |

A reader MAY have several requests in flight at once; responses can arrive in
any order and are matched by `id`.

### 3.1 `hello`

MUST be the first request on every connection. It may be repeated, for
example to learn whether the user has allowed the reader yet.

Request:

```json
{"id": 1, "op": "hello", "protocol": 1,
 "device": "Kindle PW4", "device_id": "0123456789ABCDEF"}
```

| Field | Type | |
|---|---|---|
| `protocol` | integer | Highest protocol version the reader speaks |
| `device` | string | Reader's display name (KOReader's device model/name) |
| `device_id` | string | Reader's stable kosync device id (KOReader's `device_id`) |

Response:

```json
{"id": 1, "status": "ok", "protocol": 1, "access": "allowed",
 "server_configured": true, "credentials_valid": true}
```

| Field | Type | |
|---|---|---|
| `protocol` | integer | Protocol version the proxy speaks (always present, also on error) |
| `access` | `"allowed"`, `"pending"` or `"denied"` | Whether the user lets this reader use the proxy |
| `server_configured` | boolean | Whether a server URL and account are set up on the phone |
| `credentials_valid` | boolean or null | Result of the last authentication check; null if unknown |

The proxy answers with the highest version both sides speak. If there is
none (the reader's `protocol` is below the lowest version the proxy
supports), the status is `unsupported_version` and the reader MUST NOT send
further requests on this connection.

**Access.** The proxy keeps an allowlist of bonded readers. When a reader it
has never seen says `hello`, the phone asks the user and `access` is
`"pending"`. Until it is `"allowed"`, every other operation returns
`not_allowed`. A reader SHOULD repeat `hello` every few seconds, for a few
minutes, while access is pending.

### 3.2 `auth_check`

Checks the phone's kosync account against the server (`GET /users/auth`).

```json
{"id": 2, "op": "auth_check"}
```

Response: `ok`, `auth_failed`, `offline` or `server_error`.

### 3.3 `get_progress`

Reads the server's progress for a document
(`GET /syncs/progress/:document`).

```json
{"id": 3, "op": "get_progress", "document": "0123456789abcdef0123456789abcdef"}
```

| Field | Type | |
|---|---|---|
| `document` | string | The kosync document key, computed by the reader (KOReader's partial MD5 or filename MD5) |
| `title` | string, optional | The book's title, shown in the phone's activity log. Never sent to the server |
| `reason` | string, optional | Why the reader is asking, shown in the phone's activity log: `manual`, `open` (a book was opened), `wake`, `sleep`, `close` (a book was closed) or `pages` (after page turns). A proxy shows an unknown value as is. Never sent to the server |

Response when the server has progress:

```json
{"id": 3, "status": "ok", "http_status": 200,
 "progress": {"document": "0123456789abcdef0123456789abcdef",
              "progress": "/body/DocFragment[20]/body/p[22]/img.0",
              "percentage": 0.3141, "device": "Boox (via BLE proxy)",
              "device_id": "9F1E…", "timestamp": 1765900000}}
```

`progress` has the server's fields unchanged. Status `not_found` means the
server has no progress for the document.

If the phone holds a queued write for this document (§5), it sends that first
and then reads, so the reader sees its own latest write.

Offline, this returns `offline`; the phone never answers from a cache.

### 3.4 `put_progress`

Writes progress (`PUT /syncs/progress`).

```json
{"id": 4, "op": "put_progress", "document": "0123456789abcdef0123456789abcdef",
 "progress": "/body/DocFragment[20]/body/p[22]/img.0", "percentage": 0.3141,
 "device": "Kindle PW4", "device_id": "0123456789ABCDEF"}
```

| Field | Type | |
|---|---|---|
| `document` | string | Document key |
| `progress` | string | KOReader position (xpointer or page) |
| `percentage` | number | 0.0 … 1.0 |
| `device` | string, optional | Defaults to `device` from `hello` |
| `device_id` | string, optional | Defaults to `device_id` from `hello` |
| `title` | string, optional | As in `get_progress` |
| `reason` | string, optional | As in `get_progress` |

The proxy appends ` (via BLE proxy)` to `device` before sending it.
`device_id` is sent unchanged, so the reader still recognises its own
progress when it reads it back.

Response: `ok`, with `timestamp` (integer) when the server confirmed the
write. **If the server cannot be reached, the proxy queues the write and
still answers `ok`** (without `timestamp`); see §5. "Cannot be reached"
includes a gateway answering 502, 503 or 504 on the server's behalf.

### 3.5 Unknown operations

Any other `op` returns `bad_request`.

### 3.6 Status values

| `status` | Meaning |
|---|---|
| `ok` | Done |
| `not_found` | `get_progress`: the server has no progress for this document |
| `offline` | The phone could not reach the server |
| `auth_failed` | The server rejected the phone's account, or no account is set up |
| `server_error` | The server answered with a 5xx or an unreadable response |
| `not_allowed` | This reader is not (yet) on the phone's allowlist |
| `bad_request` | Malformed request, missing field, unknown `op`, `hello` not sent first, or the server answered 4xx other than 401/403 |
| `unsupported_version` | The reader's `protocol` is not supported |

A reader MUST treat an unknown `status` as an error.

## 4. Timeouts

- The proxy answers every complete, well-formed request within **30
  seconds**.
- A reader SHOULD give up on a request after **35 seconds** and MAY retry it
  with a new `id`. Retrying `put_progress` is safe.

## 5. Offline queue (proxy behaviour, informative)

Readers do not need to do anything for this; it is described so their authors
know what `ok` means.

- A `put_progress` that cannot reach the server is stored on the phone, keeping
  only the latest write per document, until it is sent or the user clears it.
- The queue is sent when the phone's network comes back, when the user asks,
  and before any `get_progress` for the same document.
- Before sending a queued write, the proxy reads the server's current progress
  for that document. If it differs from the last progress the proxy saw from
  the server for that document, someone else has synced since, and the queued
  write is dropped (and logged on the phone) rather than overwrite it.

## 6. Versioning

This document is protocol version **1**. Adding optional fields or new status
values does not change the version. A change that existing readers cannot
ignore increments it.
