local Client = require("kosyncble/client")
local Framing = require("kosyncble/framing")
local fakes = require("fakes")

describe("client", function()
    local sched, phone, link

    before_each(function()
        sched = fakes.scheduler()
        phone = fakes.phone(sched, {
            progress = { doc1 = { document = "doc1", progress = "/body/p[3]", percentage = 0.5 } },
        })
        link = fakes.link(phone, { max_write = 24 })
    end)

    local function with_client(fn)
        return fakes.run_task(sched, function(task)
            local client = Client.new{
                link = link, json = fakes.json, clock = sched.clock,
                yield = function() task:yield() end,
            }
            return fn(client)
        end)
    end

    it("chunks requests to max_write and matches the response by id", function()
        local ok, r = with_client(function(c)
            c:hello("Kindle PW4", "KINDLE-ID")
            return c:get_progress("doc1")
        end)
        assert.is_true(ok)
        assert.are.equal("ok", r.status)
        assert.are.equal("/body/p[3]", r.progress.progress)
        assert.truthy(#link.writes > 2)
        assert.are.same({ "hello", "get_progress" }, { phone.requests[1].op, phone.requests[2].op })
        assert.are.equal(1, phone.requests[1].protocol)
        assert.are.equal("KINDLE-ID", phone.requests[1].device_id)
        assert.truthy(phone.requests[1].id ~= phone.requests[2].id)
    end)

    it("ignores responses for other ids", function()
        local ok, r = with_client(function(c)
            local stray = Framing.encode(900, fakes.json.encode{ id = 999, status = "ok" }, 24)
            for _, chunk in ipairs(stray) do link:inject({ type = "data", bytes = chunk }) end
            return c:request("hello", { protocol = 1 })
        end)
        assert.is_true(ok)
        assert.are.equal(1, r.id)
    end)

    it("times out when the phone never answers", function()
        phone.silent.get_progress = true
        local ok, err = with_client(function(c) return c:get_progress("doc1") end)
        assert.is_false(ok)
        assert.are.equal("timeout", err.code)
        assert.truthy(sched.now >= Client.REQUEST_TIMEOUT)
    end)

    it("raises non-ok statuses as status_<status>", function()
        phone.status.put_progress = "auth_failed"
        local ok, err = with_client(function(c) return c:put_progress{ document = "d" } end)
        assert.is_false(ok)
        assert.are.equal("status_auth_failed", err.code)
    end)

    it("lets get_progress report not_found and offline", function()
        local ok, r = with_client(function(c) return c:get_progress("missing") end)
        assert.is_true(ok)
        assert.are.equal("not_found", r.status)
    end)

    it("turns a closed event into link_closed with its reason", function()
        phone.silent.hello = true
        link:inject({ type = "event", event = { event = "closed", reason = "suspend" } }, 1)
        local ok, err = with_client(function(c) return c:hello("k", "id") end)
        assert.is_false(ok)
        assert.are.equal("link_closed", err.code)
        assert.are.equal("suspend", err.reason)
    end)

    it("turns an error event into its code", function()
        phone.silent.hello = true
        link:inject({ type = "event", event = { event = "error", error = "write_failed" } }, 1)
        local ok, err = with_client(function(c) return c:hello("k", "id") end)
        assert.is_false(ok)
        assert.are.equal("write_failed", err.code)
    end)

    it("ignores unknown events", function()
        link:inject({ type = "event", event = { event = "rssi", value = -40 } })
        local ok = with_client(function(c) return c:hello("k", "id") end)
        assert.is_true(ok)
    end)

    it("reports a link the daemon closed", function()
        phone.silent.hello = true
        link.remote_closed = true
        local ok, err = with_client(function(c) return c:hello("k", "id") end)
        assert.is_false(ok)
        assert.are.equal("link_closed", err.code)
    end)
end)
