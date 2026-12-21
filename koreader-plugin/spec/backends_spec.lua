local fakes = require("fakes")

-- The real backend needs KOReader's socket and HTTP modules: stand in for it.
local state = { available_at = 0, now = function() return 0 end, checks = 0 }
local FakeBackend = {
    new = function() return {
        available = function()
            state.checks = state.checks + 1
            if state.now() >= state.available_at then return true end
            return false, "Bluetooth is not running"
        end,
    } end,
}
package.loaded["kosyncble/backends/hidpassthrough"] = FakeBackend
package.loaded["kosyncble/backends/init"] = nil
local Backends = require("kosyncble/backends/init")

describe("backends wait", function()
    local sched

    before_each(function()
        sched = fakes.scheduler()
        state.now = sched.clock
        state.checks = 0
    end)

    it("returns at once when Bluetooth is already up", function()
        state.available_at = 0
        local ok, backend = fakes.run_task(sched, function(task)
            return Backends.wait(task, sched.clock, 60)
        end)
        assert.is_true(ok)
        assert.truthy(backend)
        assert.are.equal(1, state.checks)
    end)

    -- Waking from sleep: the Bluetooth stack restarts and is not available
    -- for a while. A single check gave up; waiting must find it.
    it("keeps checking until Bluetooth comes back after waking", function()
        state.available_at = 9
        local ok, backend = fakes.run_task(sched, function(task)
            return Backends.wait(task, sched.clock, 60)
        end)
        assert.is_true(ok)
        assert.truthy(backend)
        assert.truthy(sched.now >= 9 and sched.now < 9 + Backends.POLL + 0.001)
    end)

    it("gives up with unavailable and the reason once the time is up", function()
        state.available_at = math.huge
        local ok, err = fakes.run_task(sched, function(task)
            return Backends.wait(task, sched.clock, 10)
        end)
        assert.is_false(ok)
        assert.are.equal("unavailable", err.code)
        assert.truthy(tostring(err):find("Bluetooth is not running", 1, true))
        assert.truthy(sched.now >= 10 and sched.now < 10 + Backends.POLL + 0.001)
    end)

    it("checks once when not told to wait", function()
        state.available_at = math.huge
        local ok, err = fakes.run_task(sched, function(task)
            return Backends.wait(task, sched.clock, 0)
        end)
        assert.is_false(ok)
        assert.are.equal("unavailable", err.code)
        assert.are.equal(1, state.checks)
    end)
end)
