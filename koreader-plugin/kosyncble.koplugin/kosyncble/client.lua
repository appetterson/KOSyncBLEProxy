--[[--
Client for the KOSync BLE proxy protocol (docs/protocol.md), over any link a
backend opens. Stack-agnostic: it only needs a link with

    link.max_write          largest chunk one write may carry
    link:send(chunk)        one GATT write
    link:poll()             -> items, closed
                            items: { {type = "data", bytes = ...},
                                     {type = "event", event = {...}} }

Must run inside a task: requests wait by calling the `yield` function given.
--]]

local Errors = require("kosyncble/errors")
local Framing = require("kosyncble/framing")

local Client = {
    PROTOCOL = 1,
    SERVICE = "d9abbe42-d24a-4cd7-9405-20cf4a89e102",
    RX = "38b30876-2bfa-44c6-a1fe-2fc97fd66bbd", -- reader -> proxy (write)
    TX = "3f49760c-18c6-4266-938e-619d1effe8d8", -- proxy -> reader (notify)
    REQUEST_TIMEOUT = 35,
    MAX_ID = 2147483647,
}
Client.__index = Client

--- opts: link, json ({encode, decode}), clock (seconds), yield (wait one tick)
function Client.new(opts)
    return setmetatable({
        link = opts.link,
        json = opts.json,
        clock = opts.clock,
        yield = opts.yield,
        timeout = opts.timeout or Client.REQUEST_TIMEOUT,
        next_id = 1,
        next_msg = 0,
        responses = {},
        reassembler = Framing.reassembler(opts.clock),
    }, Client)
end

function Client:_send(msg)
    local payload = self.json.encode(msg)
    local msg_id = self.next_msg
    self.next_msg = (msg_id + 1) % 65536
    for _, chunk in ipairs(Framing.encode(msg_id, payload, self.link.max_write)) do
        self.link:send(chunk)
    end
end

function Client:_on_message(payload)
    local ok, msg = pcall(self.json.decode, payload)
    if ok and type(msg) == "table" and type(msg.id) == "number" then
        self.responses[msg.id] = msg
    end
end

function Client:_pump()
    local items, closed = self.link:poll()
    for _, item in ipairs(items or {}) do
        if item.type == "data" then
            local payload = self.reassembler:push(item.bytes)
            if payload then self:_on_message(payload) end
        elseif item.type == "event" then
            local ev = item.event or {}
            if ev.event == "error" then
                Errors.raise(ev.error or "internal", ev.message)
            elseif ev.event == "closed" then
                Errors.raise("link_closed", ev.reason, { reason = ev.reason })
            end
            -- Unknown events are ignored, as the GATT link contract asks.
        end
    end
    if closed then
        Errors.raise("link_closed", "connection closed")
    end
end

--- Send one request and wait for its response. Returns the response table.
function Client:request(op, fields)
    local id = self.next_id
    self.next_id = id % Client.MAX_ID + 1
    local msg = {}
    for k, v in pairs(fields or {}) do msg[k] = v end
    msg.id, msg.op = id, op
    self:_send(msg)

    local deadline = self.clock() + self.timeout
    while true do
        self:_pump()
        local response = self.responses[id]
        if response then
            self.responses[id] = nil
            return response
        end
        if self.clock() >= deadline then
            Errors.raise("timeout", op .. " got no response")
        end
        self.yield()
    end
end

--- Raise status_<status> unless the response's status is one of `allowed`.
function Client.expect(response, allowed)
    for _, status in ipairs(allowed or { "ok" }) do
        if response.status == status then return response end
    end
    Errors.raise("status_" .. tostring(response.status), response.message,
        { http_status = response.http_status })
end

function Client:hello(device, device_id)
    local r = self:request("hello", {
        protocol = Client.PROTOCOL, device = device, device_id = device_id,
    })
    return Client.expect(r)
end

--- Returns the response; status is ok (with .progress) or not_found.
-- about = {title, reason}, optional, only for the phone's activity log.
function Client:get_progress(document, about)
    about = about or {}
    return Client.expect(self:request("get_progress", {
        document = document, title = about.title, reason = about.reason,
    }),
        { "ok", "not_found", "offline" })
end

function Client:put_progress(fields)
    return Client.expect(self:request("put_progress", fields))
end

return Client
