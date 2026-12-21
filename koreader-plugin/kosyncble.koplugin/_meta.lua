local _ = require("gettext")
return {
    name = "kosyncble",
    fullname = _("Progress sync (BLE)"),
    description = _([[Push and pull reading progress through the KOSync BLE Proxy app on a phone, over Bluetooth Low Energy. Needs a Bluetooth backend; the first is kindle-hid-passthrough's GATT link.]]),
    version = "0.1",
}
