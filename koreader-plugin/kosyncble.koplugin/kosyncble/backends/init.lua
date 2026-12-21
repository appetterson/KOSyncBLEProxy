--[[--
Bluetooth backends. A backend is how this reader reaches the phone over a
particular Bluetooth stack. Add a new one by writing a module with this shape
and listing it in `Backends.list`:

    backend.id, backend.name

    backend:available() -> true | false, reason_text
        Cheap check whether the stack can be used now. May block briefly.

    backend:open(task, opts) -> link
        opts: service, write, notify (GATT UUIDs), pair (bool), peer, timeout.
        Finds a phone advertising `service`, connects over an encrypted link,
        and returns a link (see client.lua). Waits with task:yield().
        Raises Errors with the GATT link's codes on failure.
        link.peer is the phone's identity address and link.paired is true
        when this call created the bond.

  Optional, and the menu hides what a backend leaves out:

    backend:pair(task, opts) -> link     bond with a new phone
    backend:list_peers() -> {addr, ...} | nil, err
    backend:forget(addr) -> true | nil, err
--]]

local Errors = require("kosyncble/errors")

local Backends = { POLL = 2 }

--- Backend constructors in the order they are tried.
Backends.list = {
    require("kosyncble/backends/hidpassthrough"),
}

--- The first available backend, or nil and the reasons each one gave.
function Backends.detect()
    local reasons = {}
    for _, Backend in ipairs(Backends.list) do
        local backend = Backend.new()
        local ok, reason = backend:available()
        if ok then return backend end
        reasons[#reasons + 1] = reason
    end
    return nil, reasons
end

--- Inside a task: the first available backend, checking every POLL seconds
-- for up to `seconds`, since a Bluetooth stack can take a while to come
-- back after the reader wakes. Raises `unavailable` with the reasons when
-- none turns up in time.
function Backends.wait(task, clock, seconds)
    local deadline = clock() + (seconds or 0)
    while true do
        local backend, reasons = Backends.detect()
        if backend then return backend end
        if clock() >= deadline then
            Errors.raise("unavailable", table.concat(reasons, " "))
        end
        task:sleep(Backends.POLL)
    end
end

return Backends
