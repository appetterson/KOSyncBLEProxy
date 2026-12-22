--[[--
Auto sync: when to push and pull without the user asking. Pure policy, no
KOReader; main.lua feeds it reader events and runs what it says.

Triggers:
  "pages"  with `push_on_pages`, push after every `pages` page turns
  "open"   pull when a book opens
  "wake"   pull when the reader wakes up
  "sleep"  push as the reader goes to sleep
  "close"  push as a book is closed

With `no_wifi_only`, nothing runs while Wi-Fi is connected: KOReader's own
Progress sync can reach the server then.

A push skips when another device is further ahead rather than overwrite it.
A pull only ever offers to move forward; main.lua asks before moving.
--]]

local Position = require("kosyncble/position")

local AutoSync = {
    DEFAULTS = {
        enabled = false,
        no_wifi_only = true,
        push_on_pages = true,
        pages = 5,
        pull_on_open = true,
        pull_on_wake = true,
        push_on_sleep = true,
        push_on_close = true,
    },
    PAGES_MAX = 100,
}

--- The stored options with defaults filled in.
function AutoSync.options(stored)
    local opts = {}
    for k, v in pairs(AutoSync.DEFAULTS) do
        local s = stored and stored[k]
        if s == nil then opts[k] = v else opts[k] = s end
    end
    return opts
end

--- Whether `trigger` may run now under `opts`.
function AutoSync.allowed(opts, trigger, wifi_connected)
    if not opts.enabled then return false end
    if opts.no_wifi_only and wifi_connected then return false end
    if trigger == "pages" then
        return opts.push_on_pages == true and (tonumber(opts.pages) or 0) > 0
    end
    if trigger == "open" then return opts.pull_on_open == true end
    if trigger == "wake" then return opts.pull_on_wake == true end
    if trigger == "sleep" then return opts.push_on_sleep == true end
    if trigger == "close" then return opts.push_on_close == true end
    return false
end

--- What an automatic pull should do with the server's progress: "forward"
-- when another device is further on, otherwise "none". Then, for "forward",
-- how many pages on, when known.
function AutoSync.pull_decision(remote, here, device_id)
    if remote and remote.device_id ~= device_id then
        local where, pages = Position.compare(remote, here)
        if where == "ahead" then return "forward", pages end
    end
    return "none"
end

------------------------------------------------------------------------------
-- Page counter
------------------------------------------------------------------------------

local Counter = {}
Counter.__index = Counter

function AutoSync.counter()
    return setmetatable({ turns = 0 }, Counter)
end

--- Count one page turn. True once `every` turns have been counted; it stays
-- true on later turns until reset(), so a push that could not run is
-- retried on the next turn.
function Counter:turn(every)
    every = tonumber(every) or 0
    if every <= 0 then return false end
    self.turns = self.turns + 1
    return self.turns >= every
end

function Counter:reset()
    self.turns = 0
end

return AutoSync
