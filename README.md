# KOSyncBLEProxy

An Android app that syncs KOReader reading progress for ereaders that have
Bluetooth Low Energy but no internet. The phone runs a BLE GATT server; the
ereader connects to it and asks it to read and write progress on a
[kosync](https://github.com/koreader/koreader-sync-server) server.

- [docs/protocol.md](docs/protocol.md): the BLE protocol, for reader authors.
- [docs/design.md](docs/design.md): design decisions.

## Layout

| Path | |
|---|---|
| `android/` | Android app (Gradle project). |
| `android/core/` | Pure Kotlin: framing, messages, kosync client, proxy engine, offline queue. |
| `android/app/` | Android app (minSdk 31). |
| `docs/` | Protocol spec and design notes. |
| `tools/reader-client/` | Python reference reader for testing from a laptop. |
| `koreader-plugin/` | KOReader plugin (`kosyncble.koplugin`); see its [README](koreader-plugin/README.md). |

## Build

Needs a JDK 17–21 (a JRE is not enough) and the Android SDK (platform 36).

```sh
export JAVA_HOME=/path/to/jdk-21
cd android
./gradlew :core:test          # unit tests
./gradlew :app:assembleDebug  # app/build/outputs/apk/debug/app-debug.apk
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## Use

1. **Server** tab: enter the server URL, username and password, then **Test**
   (or **Register** to create the account).
2. **Status** tab: grant permissions and switch the proxy on. A persistent
   notification shows it is running.
3. Connect a reader. Accept Android's pairing prompt, then allow the reader
   from the notification (or the **Known readers** list).

## Test with the reference reader

From a Linux laptop with BlueZ:

```sh
cd tools/reader-client
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python reader.py hello                 # first time: accept pairing + allow on the phone
.venv/bin/python reader.py auth
.venv/bin/python reader.py put 0123456789abcdef0123456789abcdef "/body/p[3]" 0.12
.venv/bin/python reader.py get 0123456789abcdef0123456789abcdef
```
