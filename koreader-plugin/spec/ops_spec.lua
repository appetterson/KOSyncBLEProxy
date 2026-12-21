local Client = require("kosyncble/client")
local Ops = require("kosyncble/ops")
local Task = require("kosyncble/task")
local fakes = require("fakes")

local DOC = "0123456789abcdef0123456789abcdef"

describe("ops", function()
    local sched

    before_each(function() sched = fakes.scheduler() end)

    local function setup(phone_opts, backend_opts)
        local phone = fakes.phone(sched, phone_opts)
        local backend = fakes.backend(phone, backend_opts)
        return phone, backend, fakes.env(sched, backend)
    end

    describe("session", function()
        it("opens for the proxy service without pairing, and closes the link", function()
            local _, backend, env = setup()
            local ok = fakes.run_task(sched, function(task)
                return Ops.session(task, env, function() return true end)
            end)
            assert.is_true(ok)
            local o = backend.opens[1]
            assert.are.same({ Client.SERVICE, Client.RX, Client.TX, false },
                { o.service, o.write, o.notify, o.pair })
            assert.is_true(backend.links[1].closed)
        end)

        it("fails with access_pending before any request, and still closes", function()
            local phone, backend, env = setup{ access = { "pending" } }
            local ok, err = fakes.run_task(sched, function(task)
                return Ops.fetch(task, env, DOC)
            end)
            assert.is_false(ok)
            assert.are.equal("access_pending", err.code)
            assert.are.equal(1, #phone.requests)
            assert.is_true(backend.links[1].closed)
        end)

        it("reports access_denied", function()
            local _, _, env = setup{ access = { "denied" } }
            local ok, err = fakes.run_task(sched, function(task) return Ops.fetch(task, env, DOC) end)
            assert.is_false(ok)
            assert.are.equal("access_denied", err.code)
        end)

        it("passes the backend's open errors through", function()
            local _, _, env = setup(nil, { open_error = "not_found" })
            local ok, err = fakes.run_task(sched, function(task) return Ops.fetch(task, env, DOC) end)
            assert.is_false(ok)
            assert.are.equal("not_found", err.code)
        end)

        it("closes the link when cancelled mid-request", function()
            local phone, backend, env = setup{ silent = { get_progress = true } }
            local task_ref
            local ok, err = fakes.run_task(sched, function(task)
                task_ref = task
                return Ops.fetch(task, env, DOC)
            end, function()
                sched.schedule(2, function() task_ref:cancel() end)
            end)
            assert.is_false(ok)
            assert.are.equal("cancelled", err.code)
            assert.is_true(backend.links[1].closed)
        end)
    end)

    describe("fetch", function()
        it("returns the server's progress, or nil when there is none", function()
            local remote = { document = DOC, progress = "/p[1]", percentage = 0.3 }
            local _, _, env = setup{ progress = { [DOC] = remote } }
            local ok, got = fakes.run_task(sched, function(task) return Ops.fetch(task, env, DOC) end)
            assert.is_true(ok)
            assert.are.same(remote, got)
            local ok2, none = fakes.run_task(sched, function(task) return Ops.fetch(task, env, "other") end)
            assert.is_true(ok2)
            assert.is_nil(none)
        end)

        it("fails with status_offline when the phone is offline", function()
            local _, _, env = setup{ status = { get_progress = "offline" } }
            local ok, err = fakes.run_task(sched, function(task) return Ops.fetch(task, env, DOC) end)
            assert.is_false(ok)
            assert.are.equal("status_offline", err.code)
        end)
    end)

    describe("pull_decision", function()
        local here = { progress = "/p[5]", percentage = 0.4 }
        it("not_found without remote progress", function()
            assert.are.equal("not_found", Ops.pull_decision(nil, here))
        end)
        it("up_to_date on the same position or the same rounded percentage", function()
            assert.are.equal("up_to_date", Ops.pull_decision({ progress = "/p[5]", percentage = 0.9 }, here))
            assert.are.equal("up_to_date", Ops.pull_decision({ progress = "/p[6]", percentage = 0.40001 }, here))
        end)
        it("confirm otherwise, even when this device pushed it", function()
            assert.are.equal("confirm", Ops.pull_decision(
                { progress = "/p[9]", percentage = 0.7, device_id = "KINDLE-ID" }, here))
            assert.are.equal("confirm", Ops.pull_decision({ progress = "/p[1]", percentage = 0.1 }, here))
        end)
        it("says which way and how far, from this reader's layout", function()
            local placed = { progress = "/p[50]", percentage = 0.42,
                pages_to = function() return -4 end }
            assert.are.same({ "confirm", "behind", 4 },
                { Ops.pull_decision({ progress = "/p[46]", percentage = 0.43 }, placed) })
        end)
    end)

    describe("push", function()
        local here = { document = DOC, progress = "/p[5]", percentage = 0.4, title = "The Book", reason = "sleep" }

        it("pushes in one session when nobody is ahead", function()
            local phone, backend, env = setup{ progress = { [DOC] = {
                progress = "/p[1]", percentage = 0.1, device_id = "PHONE" } } }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, here) end)
            assert.is_true(ok)
            assert.are.same({ pushed = true, queued = false, timestamp = 1700000000 }, r)
            assert.are.equal(1, #backend.opens)
            local put = phone.requests[3]
            assert.are.same({ "put_progress", DOC, "/p[5]", 0.4, "Kindle PW4", "KINDLE-ID", here.title },
                { put.op, put.document, put.progress, put.percentage, put.device, put.device_id, put.title })
            assert.are.equal(here.title, phone.requests[2].title)
            assert.are.same({ "sleep", "sleep" }, { phone.requests[2].reason, put.reason })
        end)

        it("asks first when another device is further ahead, without writing", function()
            local remote = { progress = "/p[9]", percentage = 0.8, device_id = "PHONE" }
            local phone, _, env = setup{ progress = { [DOC] = remote } }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, here) end)
            assert.is_true(ok)
            assert.are.same({ confirm = remote }, r)
            assert.are.equal(2, #phone.requests) -- hello, get_progress
        end)

        it("does not ask when the other device is behind in this layout, whatever its percentage", function()
            -- The bug: 4 pages ahead here, but the other device's own
            -- layout gave it a higher percentage, so the push asked.
            local placed = { document = DOC, progress = "/p[50]", percentage = 0.42,
                pages_to = function() return -4 end }
            local _, _, env = setup{ progress = { [DOC] = {
                progress = "/p[46]", percentage = 0.43, device_id = "PHONE" } } }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, placed) end)
            assert.is_true(ok)
            assert.is_true(r.pushed)
        end)

        it("does not ask when this device is the one ahead", function()
            local _, _, env = setup{ progress = { [DOC] = {
                progress = "/p[9]", percentage = 0.8, device_id = "KINDLE-ID" } } }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, here) end)
            assert.is_true(ok)
            assert.is_true(r.pushed)
        end)

        it("force skips the check", function()
            local phone, _, env = setup{ progress = { [DOC] = {
                progress = "/p[9]", percentage = 0.8, device_id = "PHONE" } } }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, here, true) end)
            assert.is_true(ok)
            assert.is_true(r.pushed)
            assert.are.same({ "hello", "put_progress" }, { phone.requests[1].op, phone.requests[2].op })
        end)

        it("pushes anyway when the phone is offline and reports it queued", function()
            local _, _, env = setup{ status = { get_progress = "offline" }, put_timestamp = false }
            local ok, r = fakes.run_task(sched, function(task) return Ops.push(task, env, here) end)
            assert.is_true(ok)
            assert.are.same({ pushed = true, queued = true }, r)
        end)

        it("runs to the end blocking, as on sleep, and closes the link", function()
            local phone, backend, env = setup()
            local ok, r = Task.run_sync(function(task) return Ops.push(task, env, here) end, {
                clock = sched.clock,
                sleep = function(s) sched.now = sched.now + s end,
                timeout = 15,
            })
            assert.is_true(ok)
            assert.is_true(r.pushed)
            assert.are.equal("/p[5]", phone.progress[DOC].progress)
            assert.is_true(backend.links[1].closed)
        end)

        it("gives up blocking at the timeout when the phone never answers", function()
            local phone, backend, env = setup{ silent = { get_progress = true } }
            local ok, err = Task.run_sync(function(task) return Ops.push(task, env, here) end, {
                clock = sched.clock,
                sleep = function(s) sched.now = sched.now + s end,
                timeout = 15,
            })
            assert.is_false(ok)
            assert.are.equal("cancelled", err.code)
            assert.is_nil(phone.progress[DOC])
            assert.is_true(backend.links[1].closed)
        end)
    end)

    describe("pair", function()
        it("pairs, then waits while the app asks the user to allow", function()
            local phone, backend, env = setup{ access = { "pending", "pending", "allowed" } }
            local stages = {}
            local ok, r = fakes.run_task(sched, function(task)
                return Ops.pair(task, env, function(s) stages[#stages + 1] = s end)
            end)
            assert.is_true(ok)
            assert.are.same({ peer = "AA:BB:CC:DD:EE:FF", newly_paired = true, access = "allowed" }, r)
            assert.are.same({ "pairing", "allow" }, stages)
            assert.is_true(backend.opens[1].pair)
            assert.are.equal(Ops.PAIR_TIMEOUT, backend.opens[1].timeout)
            assert.are.equal(3, phone.hellos)
            assert.is_true(backend.links[1].closed)
        end)

        it("gives up waiting for allow after ALLOW_WAIT and reports pending", function()
            local phone, _, env = setup{ access = { "pending" } }
            local ok, r = fakes.run_task(sched, function(task)
                return Ops.pair(task, env, function() end)
            end)
            assert.is_true(ok)
            assert.are.equal("pending", r.access)
            assert.truthy(sched.now >= Ops.ALLOW_WAIT)
            assert.truthy(phone.hellos > 30)
        end)

        it("fails cleanly when the backend cannot pair", function()
            local _, _, env = setup(nil, { no_pair = true })
            local ok, err = fakes.run_task(sched, function(task)
                return Ops.pair(task, env, function() end)
            end)
            assert.is_false(ok)
            assert.are.equal("pairing_unsupported", err.code)
        end)
    end)
end)
