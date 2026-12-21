-- Test doubles: JSON, a virtual-time scheduler, and a phone behind a fake
-- backend that speaks the proxy protocol through the real framing code.

local Framing = require("kosyncble/framing")
local Errors = require("kosyncble/errors")
local Task = require("kosyncble/task")

local M = {}

------------------------------------------------------------------------------
-- JSON stand-in: Lua literals. Both ends of every test use it.
------------------------------------------------------------------------------

local function encode(v)
    local t = type(v)
    if t == "table" then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local parts = {}
        for _, k in ipairs(keys) do
            parts[#parts + 1] = "[" .. encode(k) .. "]=" .. encode(v[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    elseif t == "string" then
        return string.format("%q", v)
    else
        return tostring(v)
    end
end

M.json = {
    encode = encode,
    decode = function(s)
        local fn = assert(loadstring("return " .. s))
        setfenv(fn, {})
        return fn()
    end,
}

------------------------------------------------------------------------------
-- Virtual time
------------------------------------------------------------------------------

function M.scheduler()
    local s = { now = 0, queue = {} }
    function s.clock() return s.now end
    function s.schedule(delay, fn)
        s.queue[#s.queue + 1] = { at = s.now + delay, fn = fn }
    end
    function s.unschedule(fn)
        for i = #s.queue, 1, -1 do
            if s.queue[i].fn == fn then table.remove(s.queue, i) end
        end
    end
    function s.run(limit)
        limit = limit or 100000
        while #s.queue > 0 and limit > 0 do
            limit = limit - 1
            table.sort(s.queue, function(a, b) return a.at < b.at end)
            local item = table.remove(s.queue, 1)
            s.now = math.max(s.now, item.at)
            item.fn()
        end
    end
    return s
end

--- Run fn(task) to completion on virtual time. Returns ok, result, task.
function M.run_task(sched, fn, before_run)
    local done, ok, result
    local task = Task.new(fn, {
        schedule = sched.schedule,
        unschedule = sched.unschedule,
        on_done = function(o, r) done, ok, result = true, o, r end,
    })
    task:start()
    if before_run then before_run(task) end
    sched.run()
    assert(done, "task never finished")
    return ok, result, task
end

------------------------------------------------------------------------------
-- Phone (proxy) and its link
------------------------------------------------------------------------------

local Phone = {}
Phone.__index = Phone

--- opts: access (list of access values for successive hellos, last repeats),
--        progress (document -> progress table), status (op -> forced status),
--        silent (op -> true: never answer), put_timestamp (false = queued)
function M.phone(sched, opts)
    opts = opts or {}
    return setmetatable({
        sched = sched,
        access = opts.access or { "allowed" },
        hellos = 0,
        progress = opts.progress or {},
        status = opts.status or {},
        silent = opts.silent or {},
        put_timestamp = opts.put_timestamp,
        latency = opts.latency or 0.5,
        requests = {},
    }, Phone)
end

function Phone:handle(req)
    self.requests[#self.requests + 1] = req
    if self.silent[req.op] then return nil end
    local forced = self.status[req.op]
    if forced then return { id = req.id, status = forced } end
    if req.op == "hello" then
        self.hellos = self.hellos + 1
        local access = self.access[math.min(self.hellos, #self.access)]
        return { id = req.id, status = "ok", protocol = 1, access = access }
    elseif req.op == "get_progress" then
        local p = self.progress[req.document]
        if not p then return { id = req.id, status = "not_found" } end
        return { id = req.id, status = "ok", progress = p }
    elseif req.op == "put_progress" then
        self.progress[req.document] = {
            document = req.document, progress = req.progress,
            percentage = req.percentage, device = req.device, device_id = req.device_id,
        }
        local r = { id = req.id, status = "ok" }
        if self.put_timestamp ~= false then r.timestamp = 1700000000 end
        return r
    end
    return { id = req.id, status = "bad_request" }
end

local Link = {}
Link.__index = Link

function M.link(phone, opts)
    opts = opts or {}
    return setmetatable({
        phone = phone,
        max_write = opts.max_write or 24,
        peer = opts.peer or "AA:BB:CC:DD:EE:FF",
        paired = opts.paired or false,
        inbox = {},
        writes = {},
        closed = false,
        remote_closed = false,
        next_msg = 0,
        reassembler = Framing.reassembler(phone.sched.clock),
    }, Link)
end

function Link:send(chunk)
    assert(not self.closed, "send on closed link")
    assert(#chunk <= self.max_write, "chunk larger than max_write")
    self.writes[#self.writes + 1] = chunk
    local payload = self.reassembler:push(chunk)
    if not payload then return end
    local response = self.phone:handle(M.json.decode(payload))
    if not response then return end
    local msg_id = self.next_msg
    self.next_msg = (msg_id + 1) % 65536
    local at = self.phone.sched.now + self.phone.latency
    for _, c in ipairs(Framing.encode(msg_id, M.json.encode(response), self.max_write)) do
        self.inbox[#self.inbox + 1] = { at = at, item = { type = "data", bytes = c } }
    end
end

function Link:inject(item, delay)
    self.inbox[#self.inbox + 1] = { at = self.phone.sched.now + (delay or 0), item = item }
end

function Link:poll()
    local items, keep = {}, {}
    for _, entry in ipairs(self.inbox) do
        if entry.at <= self.phone.sched.now then
            items[#items + 1] = entry.item
        else
            keep[#keep + 1] = entry
        end
    end
    self.inbox = keep
    return items, self.remote_closed and #items == 0
end

function Link:close()
    self.closed = true
end

------------------------------------------------------------------------------
-- Backend
------------------------------------------------------------------------------

--- opts: open_error (code), on_link (fn(link) called after open), no_pair
function M.backend(phone, opts)
    opts = opts or {}
    local b = { phone = phone, opens = {}, links = {} }
    function b:open(task, o)
        self.opens[#self.opens + 1] = o
        task:yield()
        if opts.open_error then Errors.raise(opts.open_error, "fake") end
        local link = M.link(phone, { paired = o.pair })
        self.links[#self.links + 1] = link
        if opts.on_link then opts.on_link(link) end
        return link
    end
    if not opts.no_pair then
        function b:pair(task, o)
            o.pair = true
            return self:open(task, o)
        end
    end
    return b
end

function M.env(sched, backend, extra)
    local env = {
        backend = backend, json = M.json, clock = sched.clock,
        device = "Kindle PW4", device_id = "KINDLE-ID",
    }
    for k, v in pairs(extra or {}) do env[k] = v end
    return env
end

return M
