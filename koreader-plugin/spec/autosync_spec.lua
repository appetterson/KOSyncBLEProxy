local AutoSync = require("kosyncble/autosync")

describe("autosync", function()
    describe("options", function()
        it("fills in the defaults", function()
            assert.are.same({
                enabled = false, no_wifi_only = true, push_on_pages = true, pages = 5,
                pull_on_open = true, pull_on_wake = true, push_on_sleep = true,
                push_on_close = true,
            }, AutoSync.options(nil))
        end)

        it("keeps stored values, false included", function()
            local o = AutoSync.options{ enabled = true, pull_on_wake = false, pages = 0 }
            assert.is_true(o.enabled)
            assert.is_false(o.pull_on_wake)
            assert.are.equal(0, o.pages)
            assert.is_true(o.push_on_sleep)
        end)
    end)

    describe("allowed", function()
        local on = function(extra)
            local o = AutoSync.options{ enabled = true }
            for k, v in pairs(extra or {}) do o[k] = v end
            return o
        end

        it("never while auto sync is off", function()
            local o = AutoSync.options(nil)
            for _, trigger in ipairs{ "pages", "open", "wake", "sleep", "close" } do
                assert.is_false(AutoSync.allowed(o, trigger, false))
            end
        end)

        it("each trigger follows its own option", function()
            assert.is_true(AutoSync.allowed(on(), "pages", false))
            assert.is_true(AutoSync.allowed(on(), "open", false))
            assert.is_true(AutoSync.allowed(on(), "wake", false))
            assert.is_true(AutoSync.allowed(on(), "sleep", false))
            assert.is_true(AutoSync.allowed(on(), "close", false))
            assert.is_false(AutoSync.allowed(on{ push_on_pages = false }, "pages", false))
            assert.is_false(AutoSync.allowed(on{ pages = 0 }, "pages", false))
            assert.is_false(AutoSync.allowed(on{ pull_on_open = false }, "open", false))
            assert.is_false(AutoSync.allowed(on{ pull_on_wake = false }, "wake", false))
            assert.is_false(AutoSync.allowed(on{ push_on_sleep = false }, "sleep", false))
            assert.is_false(AutoSync.allowed(on{ push_on_close = false }, "close", false))
        end)

        it("not while Wi-Fi is connected, unless told to sync anyway", function()
            assert.is_false(AutoSync.allowed(on(), "wake", true))
            assert.is_true(AutoSync.allowed(on{ no_wifi_only = false }, "wake", true))
            assert.is_false(AutoSync.allowed(on(), "close", true))
            assert.is_true(AutoSync.allowed(on{ no_wifi_only = false }, "close", true))
        end)
    end)

    describe("pull_decision", function()
        local here = { progress = "/body/p[3]", percentage = 0.30 }

        it("forward when another device is further on", function()
            assert.are.equal("forward", AutoSync.pull_decision(
                { progress = "/body/p[9]", percentage = 0.50, device_id = "PHONE" }, here, "ME"))
        end)

        it("none when another device is behind, or level", function()
            assert.are.equal("none", AutoSync.pull_decision(
                { progress = "/body/p[1]", percentage = 0.10, device_id = "PHONE" }, here, "ME"))
            assert.are.equal("none", AutoSync.pull_decision(
                { progress = "/body/p[4]", percentage = 0.30001, device_id = "PHONE" }, here, "ME"))
        end)

        it("goes by this reader's layout over the percentages", function()
            local placed = { progress = "/body/p[3]", percentage = 0.30,
                pages_to = function(to) return to == "/body/p[9]" and 6 or -4 end }
            assert.are.same({ "forward", 6 }, { AutoSync.pull_decision(
                { progress = "/body/p[9]", percentage = 0.20, device_id = "PHONE" }, placed, "ME") })
            assert.are.equal("none", AutoSync.pull_decision(
                { progress = "/body/p[1]", percentage = 0.50, device_id = "PHONE" }, placed, "ME"))
        end)

        it("none for this device's own progress, or none at all", function()
            assert.are.equal("none", AutoSync.pull_decision(
                { progress = "/body/p[9]", percentage = 0.50, device_id = "ME" }, here, "ME"))
            assert.are.equal("none", AutoSync.pull_decision(nil, here, "ME"))
        end)
    end)

    describe("counter", function()
        it("fires on the nth turn and keeps firing until reset", function()
            local c = AutoSync.counter()
            assert.is_false(c:turn(3))
            assert.is_false(c:turn(3))
            assert.is_true(c:turn(3))
            assert.is_true(c:turn(3))
            c:reset()
            assert.is_false(c:turn(3))
        end)

        it("never fires when off", function()
            local c = AutoSync.counter()
            for _ = 1, 10 do assert.is_false(c:turn(0)) end
        end)
    end)
end)
