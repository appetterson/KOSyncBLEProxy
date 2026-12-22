--[[--
The plugin's operations (pair, pull, push), independent of KOReader and of
the Bluetooth stack. Each runs inside a task and opens one session per call:
open the link, hello, the requests, close.

env:
  backend     a backend (see backends/init.lua)
  json        {encode, decode}
  clock       seconds, monotonic
  device      this reader's display name
  device_id   this reader's kosync device_id
  open_timeout  seconds for the backend to find and connect to the phone

Why a request was made (`reason`, protocol §3.3) is one of Ops.REASONS.
--]]

local Client = require("kosyncble/client")
local Errors = require("kosyncble/errors")
local Position = require("kosyncble/position")

local Ops = {
    OPEN_TIMEOUT = 30,
    PAIR_TIMEOUT = 90,      -- the user has to accept on the phone
    ALLOW_WAIT = 120,       -- then allow the reader in the app
    ALLOW_POLL = 3,
    -- Why a pull or push ran, for the phone's activity log.
    REASONS = { "manual", "open", "wake", "sleep", "close", "pages" },
}

local function gatt(opts)
    opts.service, opts.write, opts.notify = Client.SERVICE, Client.RX, Client.TX
    return opts
end

local function new_client(task, env, link)
    return Client.new{
        link = link, json = env.json, clock = env.clock,
        yield = function() task:yield() end,
    }
end

local function check_access(hello)
    if hello.access ~= "allowed" then
        Errors.raise("access_" .. tostring(hello.access))
    end
end

--- Open a session, say hello, run body(client), always close the link.
function Ops.session(task, env, body)
    local link = env.backend:open(task, gatt{
        pair = false, timeout = env.open_timeout or Ops.OPEN_TIMEOUT,
    })
    local ok, result = pcall(function()
        local client = new_client(task, env, link)
        check_access(client:hello(env.device, env.device_id))
        return body(client)
    end)
    link:close()
    if not ok then error(result, 0) end
    return result
end

--- What a pull should do with the server's progress.
-- Returns "not_found", "up_to_date" or "confirm", then for "confirm" where
-- the server's position is ("ahead" or "behind") and how many pages away,
-- when known.
function Ops.pull_decision(remote, here)
    if not remote then return "not_found" end
    local where, pages = Position.compare(remote, here)
    if where == "same" then return "up_to_date" end
    return "confirm", where, pages
end

--- Whether a push should ask first: only when another device is further on.
-- Returns "push" or "confirm".
function Ops.push_decision(remote, here, device_id)
    if remote and remote.device_id ~= device_id
            and Position.compare(remote, here) == "ahead" then
        return "confirm"
    end
    return "push"
end

--- Read the server's progress. Returns the progress table, or nil if none.
-- about = {title, reason}, optional, for the phone's activity log.
function Ops.fetch(task, env, document, about)
    return Ops.session(task, env, function(client)
        local r = client:get_progress(document, about)
        if r.status == "offline" then Errors.raise("status_offline", r.message) end
        if r.status == "not_found" then return nil end
        return r.progress
    end)
end

--- Push progress. here = {document, progress, percentage, title, reason};
-- title and reason only go to the phone's activity log.
-- Unless force is set, first checks the server, and returns
-- {confirm = remote} without writing when another device is further on.
-- Otherwise returns {pushed = true, queued = bool, timestamp = n}.
function Ops.push(task, env, here, force)
    return Ops.session(task, env, function(client)
        if not force then
            local r = client:get_progress(here.document, here)
            -- Offline: push anyway, the phone queues it (protocol §5).
            local remote = r.status == "ok" and r.progress or nil
            if Ops.push_decision(remote, here, env.device_id) == "confirm" then
                return { confirm = remote }
            end
        end
        local p = client:put_progress{
            document = here.document, progress = here.progress,
            percentage = here.percentage, title = here.title, reason = here.reason,
            device = env.device, device_id = env.device_id,
        }
        return { pushed = true, queued = p.timestamp == nil, timestamp = p.timestamp }
    end)
end

--- Pair with a phone and wait for the app to allow this reader.
-- on_stage(stage) is called with "pairing", then "allow" if the app asks
-- the user. Returns {peer, newly_paired, access}.
function Ops.pair(task, env, on_stage)
    if not env.backend.pair then Errors.raise("pairing_unsupported") end
    on_stage("pairing")
    local link = env.backend:pair(task, gatt{ timeout = Ops.PAIR_TIMEOUT })
    local ok, result = pcall(function()
        local client = new_client(task, env, link)
        local hello = client:hello(env.device, env.device_id)
        if hello.access == "pending" then
            on_stage("allow")
            local deadline = env.clock() + Ops.ALLOW_WAIT
            while hello.access == "pending" and env.clock() < deadline do
                task:sleep(Ops.ALLOW_POLL)
                hello = client:hello(env.device, env.device_id)
            end
        end
        return { peer = link.peer, newly_paired = link.paired, access = hello.access }
    end)
    link:close()
    if not ok then error(result, 0) end
    return result
end

return Ops
