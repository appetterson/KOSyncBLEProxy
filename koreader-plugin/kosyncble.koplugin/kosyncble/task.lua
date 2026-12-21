--[[--
Runs an operation as a coroutine, stepped by a scheduler, so KOReader's UI
stays live and the user can cancel.

KOReader is single-threaded: an operation that waits on the phone must give
the event loop back. Inside a task, code calls task:yield() (wait one tick)
or task:sleep(s). Both raise a `cancelled` error once task:cancel() is called,
so the operation's own cleanup (closing the link) runs as the error unwinds.

    local t = Task.new(function(task) ... return result end, {
        schedule = function(delay, fn) UIManager:scheduleIn(delay, fn) end,
        unschedule = function(fn) UIManager:unschedule(fn) end,
        on_done = function(ok, result_or_err) ... end,
    })
    t:start()
--]]

local Errors = require("kosyncble/errors")

local Task = { TICK = 0.1 }
Task.__index = Task

local function handler(e)
    if type(e) == "table" then return e end
    return Errors.new("internal", debug.traceback(tostring(e), 2))
end

function Task.new(fn, opts)
    local self = setmetatable({
        schedule = opts.schedule,
        unschedule = opts.unschedule,
        on_done = opts.on_done,
        tick = opts.tick or Task.TICK,
        cancelled = false,
        done = false,
    }, Task)
    self.co = coroutine.create(function()
        return xpcall(fn, handler, self)
    end)
    self._step_cb = function()
        self._pending = false
        self:_step()
    end
    return self
end

function Task:start()
    if self.cancelled then
        -- Cancelled before it began: end without running any of it.
        self:_finish(false, Errors.new("cancelled"))
        return self
    end
    self:_step()
    return self
end

function Task:_step()
    if self.done then return end
    local resumed, ok, result = coroutine.resume(self.co)
    if not resumed then
        -- A failure outside xpcall: should not happen, but never leave the task hanging.
        return self:_finish(false, handler(ok))
    end
    if coroutine.status(self.co) == "dead" then
        return self:_finish(ok, result)
    end
    -- Still running: `ok` is the delay passed to coroutine.yield.
    self._pending = true
    self.schedule(ok or self.tick, self._step_cb)
end

function Task:_finish(ok, result)
    self.done = true
    if self.on_done then self.on_done(ok, result) end
end

--- Ask the operation to stop. It ends with a `cancelled` error.
function Task:cancel()
    if self.done or self.cancelled then return end
    self.cancelled = true
    if self._pending then
        if self.unschedule then self.unschedule(self._step_cb) end
        self._pending = false
        self:_step()
    end
end

function Task:check()
    if self.cancelled then Errors.raise("cancelled") end
end

--- Give the UI one tick, then carry on.
function Task:yield()
    self:check()
    coroutine.yield(nil)
    self:check()
end

function Task:sleep(seconds)
    self:check()
    coroutine.yield(seconds)
    self:check()
end

--- Run fn(task) to the end without the event loop, blocking the caller.
-- For work that must finish before KOReader stops, such as a push as the
-- reader goes to sleep. Cancels the task once `timeout` seconds have passed.
-- opts: clock (seconds), sleep(seconds), timeout. Returns ok, result.
function Task.run_sync(fn, opts)
    local pending, delay
    local done, ok, result
    local task = Task.new(fn, {
        schedule = function(d, cb) pending, delay = cb, d end,
        unschedule = function() pending = nil end,
        on_done = function(o, r) done, ok, result = true, o, r end,
    })
    local deadline = opts.clock() + opts.timeout
    task:start()
    while not done do
        if not task.cancelled and opts.clock() >= deadline then
            task:cancel()
        elseif pending then
            local cb = pending
            pending = nil
            opts.sleep(delay)
            cb()
        else
            break
        end
    end
    return ok, result
end

return Task
