local fakes = require("fakes")
local Task = require("kosyncble/task")

describe("task", function()
    it("returns the operation's result", function()
        local sched = fakes.scheduler()
        local ok, result = fakes.run_task(sched, function(task)
            task:sleep(5)
            task:yield()
            return "done"
        end)
        assert.is_true(ok)
        assert.are.equal("done", result)
        assert.truthy(sched.now >= 5)
    end)

    it("reports structured errors as they are", function()
        local ok, err = fakes.run_task(fakes.scheduler(), function()
            require("kosyncble/errors").raise("busy", "x")
        end)
        assert.is_false(ok)
        assert.are.equal("busy", err.code)
    end)

    it("wraps plain Lua errors as internal", function()
        local ok, err = fakes.run_task(fakes.scheduler(), function()
            local t = nil
            return t.field
        end)
        assert.is_false(ok)
        assert.are.equal("internal", err.code)
    end)

    it("cancels a sleeping task at once and unwinds its cleanup", function()
        local sched = fakes.scheduler()
        local cleaned = false
        local ok, err = fakes.run_task(sched, function(task)
            local good, e = pcall(function() task:sleep(60) end)
            cleaned = true
            error(e, 0)
        end, function(task) task:cancel() end)
        assert.is_false(ok)
        assert.are.equal("cancelled", err.code)
        assert.is_true(cleaned)
        assert.are.equal(0, sched.now)
    end)

    it("never runs a task cancelled before it starts", function()
        local ran, done, ok, err = false
        local task = Task.new(function() ran = true end, {
            schedule = function() end,
            on_done = function(o, r) done, ok, err = true, o, r end,
        })
        task:cancel()
        task:start()
        assert.is_false(ran)
        assert.is_true(done)
        assert.is_false(ok)
        assert.are.equal("cancelled", err.code)
    end)

    describe("run_sync", function()
        local function clock()
            local c = { now = 0 }
            c.clock = function() return c.now end
            c.sleep = function(s) c.now = c.now + s end
            return c
        end

        it("runs to the end, sleeping for each wait", function()
            local c = clock()
            local ok, result = Task.run_sync(function(task)
                task:sleep(2)
                task:yield()
                return "done"
            end, { clock = c.clock, sleep = c.sleep, timeout = 10 })
            assert.is_true(ok)
            assert.are.equal("done", result)
            assert.are.equal(2 + Task.TICK, c.now)
        end)

        it("cancels at the timeout and unwinds cleanup", function()
            local c = clock()
            local cleaned = false
            local ok, err = Task.run_sync(function(task)
                local good, e = pcall(function()
                    while true do task:sleep(1) end
                end)
                cleaned = true
                error(e, 0)
            end, { clock = c.clock, sleep = c.sleep, timeout = 5 })
            assert.is_false(ok)
            assert.are.equal("cancelled", err.code)
            assert.is_true(cleaned)
            assert.are.equal(5, c.now)
        end)
    end)
end)
