--[[--
Backend for kindle-hid-passthrough's GATT link: the daemon owns the radio
and relays GATT writes and notifications over TCP on 127.0.0.1:8324, and
manages bonds through its HTTP API on 8321.
See docs/gatt-link.md in kindle-hid-passthrough.
--]]

local Errors = require("kosyncble/errors")
local http = require("socket.http")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local _ = require("gettext")

local HidPassthrough = {
    id = "hidpassthrough",
    name = "kindle-hid-passthrough",
    HOST = "127.0.0.1",
    API_PORT = 8321,
    LINK_PORT = 8324,
    HTTP_TIMEOUT = 3,
    CONNECT_TIMEOUT = 2,
    -- The daemon enforces the handshake timeout; this is only a backstop.
    REPLY_MARGIN = 10,
    FRAME_WRITE = 0x01,
    FRAME_DATA = 0x01,
    FRAME_EVENT = 0x02,
}
HidPassthrough.__index = HidPassthrough

function HidPassthrough.new(opts)
    opts = opts or {}
    return setmetatable({ json = opts.json or rapidjson }, HidPassthrough)
end

------------------------------------------------------------------------------
-- HTTP API (bonds, availability)
------------------------------------------------------------------------------

function HidPassthrough:_api(path)
    local chunks = {}
    local saved = http.TIMEOUT
    http.TIMEOUT = self.HTTP_TIMEOUT
    local ok, code = http.request{
        url = string.format("http://%s:%d%s", self.HOST, self.API_PORT, path),
        sink = ltn12.sink.table(chunks),
        create = function()
            local s = socket.tcp()
            s:settimeout(self.HTTP_TIMEOUT)
            return s
        end,
    }
    http.TIMEOUT = saved
    if not ok then return nil, tostring(code) end
    if code ~= 200 then return nil, "HTTP " .. tostring(code) end
    local decoded, data = pcall(self.json.decode, table.concat(chunks))
    if not decoded or type(data) ~= "table" then return nil, "bad JSON from daemon" end
    return data
end

function HidPassthrough:_peers()
    local data, err = self:_api("/gatt-link/peers")
    if not data then
        return nil, _("The kindle-hid-passthrough daemon is not running.")
    end
    if data.ok == false then
        return nil, _("kindle-hid-passthrough is too old for phone sync. Update it.")
    end
    if not data.enabled then
        return nil, _("GATT link is off. Set enabled = true under [gatt_link] in kindle-hid-passthrough's config.ini, then restart the daemon.")
    end
    return data
end

function HidPassthrough:available()
    local data, reason = self:_peers()
    if not data then return false, reason end
    if not data.available then
        return false, _("Bluetooth is not running in kindle-hid-passthrough. Start it from BT Manager.")
    end
    return true
end

function HidPassthrough:list_peers()
    local data, reason = self:_peers()
    if not data then return nil, reason end
    return data.peers or {}
end

function HidPassthrough:forget(address)
    local data, err = self:_api("/gatt-link/remove?addr=" .. address)
    if not data then return nil, err end
    if not data.ok then return nil, data.message or data.error end
    return true
end

------------------------------------------------------------------------------
-- Link (TCP to the daemon)
------------------------------------------------------------------------------

local Link = {}
Link.__index = Link

local function send_all(task, sock, data)
    local i = 1
    while i <= #data do
        local last, err, partial = sock:send(data, i)
        if last then
            i = last + 1
        elseif err == "timeout" then
            i = partial + 1
            task:yield()
        else
            Errors.raise("link_closed", err)
        end
    end
end

--- Read whatever is waiting. Returns true if the daemon closed the socket.
local function fill(self)
    -- "*a" with timeout 0 hands back what is buffered as the partial result.
    local data, err, partial = self.sock:receive("*a")
    local got = data or partial
    if got and #got > 0 then self.buf = self.buf .. got end
    return data ~= nil or err == "closed"
end

function Link:send(chunk)
    local n = #chunk
    send_all(self.task, self.sock, string.char(HidPassthrough.FRAME_WRITE,
        math.floor(n / 256), n % 256) .. chunk)
end

function Link:poll()
    local closed = fill(self)
    local items = {}
    while #self.buf >= 3 do
        local ftype, hi, lo = self.buf:byte(1, 3)
        local len = hi * 256 + lo
        if #self.buf < 3 + len then break end
        local payload = self.buf:sub(4, 3 + len)
        self.buf = self.buf:sub(4 + len)
        if ftype == HidPassthrough.FRAME_DATA then
            items[#items + 1] = { type = "data", bytes = payload }
        elseif ftype == HidPassthrough.FRAME_EVENT then
            local ok, event = pcall(self.json.decode, payload)
            if ok and type(event) == "table" then
                items[#items + 1] = { type = "event", event = event }
            end
        end
    end
    return items, closed and #items == 0
end

function Link:close()
    if self.sock then
        self.sock:close()
        self.sock = nil
    end
end

function HidPassthrough:open(task, opts)
    local sock = socket.tcp()
    sock:settimeout(self.CONNECT_TIMEOUT)
    local ok, err = sock:connect(self.HOST, self.LINK_PORT)
    if not ok then
        sock:close()
        Errors.raise("unavailable", "GATT link port: " .. tostring(err))
    end
    sock:settimeout(0)
    local link = setmetatable({ sock = sock, task = task, json = self.json, buf = "" }, Link)

    local good, result = pcall(function()
        send_all(task, sock, self.json.encode{
            v = 1, service = opts.service, write = opts.write, notify = opts.notify,
            pair = opts.pair and true or false, peer = opts.peer, timeout = opts.timeout,
        } .. "\n")
        local deadline = os.time() + opts.timeout + self.REPLY_MARGIN
        while not link.buf:find("\n", 1, true) do
            if fill(link) and not link.buf:find("\n", 1, true) then
                Errors.raise("unavailable", "the daemon closed the connection")
            end
            if os.time() > deadline then Errors.raise("timeout", "no handshake reply") end
            task:yield()
        end
        local nl = link.buf:find("\n", 1, true)
        local line = link.buf:sub(1, nl - 1)
        link.buf = link.buf:sub(nl + 1)
        local decoded, reply = pcall(self.json.decode, line)
        if not decoded or type(reply) ~= "table" then
            Errors.raise("internal", "bad handshake reply")
        end
        if not reply.ok then Errors.raise(reply.error or "internal", reply.message) end
        link.max_write = reply.max_write
        link.peer = reply.peer
        link.paired = reply.paired
    end)
    if not good then
        link:close()
        error(result, 0)
    end
    return link
end

function HidPassthrough:pair(task, opts)
    opts.pair = true
    return self:open(task, opts)
end

return HidPassthrough
