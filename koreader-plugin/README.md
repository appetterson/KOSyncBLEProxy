# kosyncble.koplugin

A KOReader plugin that pushes and pulls reading progress through the
KOSync BLE Proxy app on a phone, over Bluetooth Low Energy. It speaks the
protocol in [../docs/protocol.md](../docs/protocol.md).

The plugin can't use Bluetooth itself. It reaches the phone through a
**backend** for whichever Bluetooth stack the reader runs. The only backend
so far is [kindle-hid-passthrough](https://github.com/zampierilucas/kindle-hid-passthrough)'s
GATT link, which needs that daemon to be running with this in its `config.ini`:

```ini
[gatt_link]
enabled = true
```

## Install

Copy `kosyncble.koplugin/` into KOReader's `plugins/` folder and restart
KOReader. The menu is under **Tools → Progress sync (BLE)**.

## Use

1. Open KOSync BLE Proxy on the phone, set up the server, and switch the
   proxy on.
2. **Pair phone**. Accept the pairing request on the phone, then allow the
   reader in the app's notification. Give the phone a name if you like.
3. In a book, **Push progress to phone** or **Pull progress from phone**.
   - Push checks the server first. If another device is further ahead, it
     asks before overwriting. If the phone is offline, the phone queues the
     push.
   - Pull asks before moving to the synced position, and says how many pages
     ahead of or behind you it is.
   - "Further ahead" is measured in this reader's own layout: the synced
     position is looked up in the book as it is laid out here, so a device
     with a different font or screen cannot look ahead when it is behind.
     Percentages are compared only when the position cannot be found in
     this copy of the book (another edition, say).
4. **Paired phones** lists bonded phones, with Rename and Remove. After
   removing a phone, also forget the reader in the phone's Bluetooth settings.

### Auto sync

**Auto sync** (off by default) pushes and pulls on its own:

| Option | Default | |
|---|---|---|
| Only when Wi-Fi is disconnected | on | Skip auto sync while Wi-Fi is connected, when KOReader's own Progress sync can reach the server. |
| Push on page turns | on | Push every few page turns while reading. |
| Pages between pushes | 5 | How many page turns between those pushes. |
| Pull on open | on | When a book opens, pull and offer to move forward if another device is further on. |
| Pull on wake | on | When the reader wakes, pull and offer to move forward if another device is further on. |
| Push on sleep | on | Push as the reader goes to sleep. KOReader waits up to 15 seconds for the phone. |
| Push on close | on | Push as a book is closed, or another one opened. It tries for up to 8 seconds, carrying on in the file browser or the next book. |

Pulls on open and wake show *Checking with phone for latest position…*,
and pushes on sleep and close show *Sending latest position to phone…*. All
but the push on sleep have a **Cancel** button: KOReader ignores taps once
the reader is going to sleep. When a pull on open or wake cannot reach the
phone, it says *Cannot connect to phone.* Other auto sync errors only go to
KOReader's log, and page-turn pushes show nothing. Auto sync skips a push
rather than overwrite another device that is further on. A pull only ever
offers to move forward, and asks first, saying how many pages ahead the other
device is: **Go** moves there, **Stay** keeps your place. Stay is not
remembered, so the next pull asks again. A push or pull from the menu
cancels a running auto sync.

Some Kindles switch Bluetooth off as the screensaver comes up and take a
while to bring it back after waking. Pull on open and Pull on wake wait up
to a minute for it. Push on sleep needs a kindle-hid-passthrough that holds
Bluetooth for the GATT link at the screensaver; with an older daemon it is
skipped on those Kindles.

**Document key** must match what your other devices use. The default follows
KOReader's own Progress sync (kosync) setting.

## Layout

| File | |
|---|---|
| `main.lua` | Menus, dialogs and reader events |
| `kosyncble/ops.lua` | Pair, pull and push, without UI |
| `kosyncble/autosync.lua` | Auto sync options and decisions |
| `kosyncble/position.lua` | Which of two reading positions is further on |
| `kosyncble/client.lua` | The proxy protocol over any link |
| `kosyncble/framing.lua` | Chunking and reassembly (protocol §2) |
| `kosyncble/task.lua` | Runs operations as coroutines so the UI stays live and can cancel |
| `kosyncble/backends/` | One module per Bluetooth stack; `init.lua` documents the interface |
| `kosyncble/dockey.lua` | Document key strategies |

To add a Bluetooth stack, write a module with the interface described in
`kosyncble/backends/init.lua` and add it to `Backends.list`. The protocol,
operations and UI don't change.

## Tests

```sh
cd koreader-plugin
luajit spec/run.lua     # no dependencies
busted                  # if busted is installed
```

The specs cover framing, the task runner, the client, the operations and
auto sync, running against a fake phone and backend. `main_spec.lua` runs
`main.lua`'s reader events against stand-ins for the KOReader modules it
uses. The kindle-hid-passthrough backend and the menus and dialogs need
KOReader and are tested by hand on the Kindle.
