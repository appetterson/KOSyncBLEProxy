-- main.lua against stand-ins for the KOReader modules it needs, a fake
-- phone and virtual time. Covers the reader events auto sync hangs off.

local fakes = require("fakes")

-- history: every widget shown, in order. visible: those not closed since.
local sched, history, visible, logged, wifi, repaints
local fake_backend

local function stub(name, value) package.loaded[name] = value end

local function reset_world()
    sched = fakes.scheduler()
    history, visible, logged, wifi, repaints = {}, {}, {}, false, 0
end
reset_world()

local function log(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    logged[#logged + 1] = table.concat(parts, " ")
end

local gettext = setmetatable({
    ngettext = function(one, many, n) return n == 1 and one or many end,
}, { __call = function(_, s) return s end })

stub("gettext", gettext)
stub("logger", { info = log, warn = log, dbg = log })
stub("rapidjson", fakes.json)
stub("socket", {
    gettime = function() return sched.now end,
    sleep = function(s) sched.now = sched.now + s end,
})
stub("ffi/util", { template = function(s, ...)
    local args = { ... }
    return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
end })
stub("optmath", {
    round = function(x) return math.floor(x + 0.5) end,
    roundPercent = function(x) return math.floor(x * 10000 + 0.5) / 10000 end,
})
stub("datastorage", { getSettingsDir = function() return "/settings" end })
stub("device", { model = "Kindle PW4" })
stub("ui/event", { new = function(_, name, ...) return { name = name, args = { ... } } end })
stub("ui/network/manager", { isConnected = function() return wifi end })
local function widget(kind) return { new = function(_, t) t.kind = kind; return t end } end
stub("ui/widget/buttondialog", widget("dialog"))
stub("ui/widget/confirmbox", widget("confirm"))
stub("ui/widget/infomessage", widget("info"))
stub("ui/widget/inputdialog", widget("input"))
stub("ui/widget/spinwidget", widget("spin"))
stub("ui/uimanager", {
    show = function(_, w)
        history[#history + 1] = w
        visible[#visible + 1] = w
    end,
    close = function(_, w)
        for i, v in ipairs(visible) do
            if v == w then table.remove(visible, i) break end
        end
    end,
    forceRePaint = function() repaints = repaints + 1 end,
    scheduleIn = function(_, delay, fn) sched.schedule(delay, fn) end,
    unschedule = function(_, fn) sched.unschedule(fn) end,
})
stub("ui/widget/container/widgetcontainer", {
    extend = function(_, t) t.__index = t; return t end,
})
stub("luasettings", { open = function()
    local data = {}
    return {
        readSetting = function(_, k, default)
            if data[k] == nil then return default end
            return data[k]
        end,
        saveSetting = function(_, k, v) data[k] = v end,
        flush = function() end,
    }
end })
stub("kosyncble/dockey", {
    DEFAULT = "file",
    strategies = {},
    get = function() return { key = function() return "DOC" end } end,
    kosync_settings = function() return {} end,
})
stub("kosyncble/backends/init", {
    POLL = 2,
    detect = function()
        if fake_backend then return fake_backend end
        return nil, { "no Bluetooth" }
    end,
    wait = function() return fake_backend end,
})
G_reader_settings = { readSetting = function() return "KINDLE-ID" end }

local KOSyncBLE = dofile(debug.getinfo(1, "S").source:sub(2):match("(.*/)")
    .. "../kosyncble.koplugin/main.lua")

--- A plugin in a reader with a book open at `progress`.
local function reader(progress, auto)
    local ui = {
        menu = { registerToMainMenu = function() end },
        doc_props = { display_title = "The Hobbit" },
        document = {
            info = { has_pages = false },
            isXPointerInDocument = function() return false end,
        },
    }
    ui.rolling = {
        getLastProgress = function() return ui.progress end,
        getLastPercent = function() return ui.percent end,
    }
    ui.progress, ui.percent = progress, 0.30
    local plugin = setmetatable({ ui = ui }, KOSyncBLE)
    plugin:init()
    local stored = { enabled = true }
    for k, v in pairs(auto or {}) do stored[k] = v end
    plugin.settings:saveSetting("auto_sync", stored)
    return plugin, ui
end

local function requests(phone, op)
    local n = {}
    for i, r in ipairs(phone.requests) do
        if r.op == op then n[#n + 1] = r; r.index = i end
    end
    return n
end

local function puts(phone) return requests(phone, "put_progress") end

--- The widgets of `kind` in `list`.
local function of(kind, list)
    local n = {}
    for _, w in ipairs(list) do
        if w.kind == kind then n[#n + 1] = w end
    end
    return n
end

local SENDING = "Sending latest position to phone…"
local CHECKING = "Checking with phone for latest position…"

describe("main push on close", function()
    local phone

    before_each(function()
        reset_world()
        phone = fakes.phone(sched)
        fake_backend = fakes.backend(phone)
    end)

    it("pushes once when a book is closed after reading, with a message", function()
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        local notice = of("dialog", visible)
        assert.are.equal(1, #notice)
        assert.are.equal(SENDING, notice[1].title)
        assert.are.equal("Cancel", notice[1].buttons[1][1].text)
        assert.is_true(notice[1].modal)
        sched.run()
        local p = puts(phone)
        assert.are.equal(1, #p)
        assert.are.equal("/body/p[3]", p[1].progress)
        assert.are.equal("close", p[1].reason)
        assert.are.equal(0, #visible)
        -- Closing again with nothing new to send does not reach for the phone.
        plugin:onCloseDocument()
        sched.run()
        assert.are.equal(1, #fake_backend.opens)
        assert.are.equal(1, #history)
    end)

    it("skips the push when page turns have already sent this position", function()
        local plugin = reader("/body/p[3]", { pages = 1 })
        plugin:onPageUpdate()
        sched.run()
        assert.are.equal(1, #puts(phone))
        plugin:onCloseDocument()
        sched.run()
        assert.are.equal(1, #fake_backend.opens)
        assert.are.equal(0, #history)
    end)

    it("pushes what was read since the last page-turn push", function()
        local plugin, ui = reader("/body/p[3]", { pages = 1 })
        plugin:onPageUpdate()
        sched.run()
        ui.progress = "/body/p[4]"
        plugin:onCloseDocument()
        sched.run()
        local p = puts(phone)
        assert.are.equal(2, #p)
        assert.are.equal("/body/p[4]", p[2].progress)
    end)

    it("carries on after the reader closes", function()
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        plugin:onCloseWidget()
        sched.run()
        assert.are.equal(1, #puts(phone))
        assert.are.equal(0, #visible)
    end)

    it("stops on Cancel, without an error", function()
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        sched.run(2)
        assert.are.equal(1, #fake_backend.opens)
        of("dialog", visible)[1].buttons[1][1].callback()
        sched.run()
        assert.are.equal(0, #puts(phone))
        assert.are.equal(0, #visible)
        assert.are.equal(1, #history)
    end)

    it("gives up after CLOSE_TIMEOUT", function()
        phone.silent.put_progress = true
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        sched.run()
        assert.is_true(sched.now <= KOSyncBLE.CLOSE_TIMEOUT + 0.5)
        assert.are.equal(0, #visible)
        assert.are.equal(1, #history)
        assert.truthy(logged[#logged]:find("cancelled", 1, true))
    end)

    it("makes the next book's pull wait for it", function()
        -- Slow enough that the push is still running when the pull is due.
        phone.latency = 2
        reader("/body/p[3]"):onCloseDocument()
        local next_book = reader("/body/p[50]")
        next_book:onReaderReady()
        sched.run()
        local put = puts(phone)[1]
        local gets = requests(phone, "get_progress")
        assert.are.equal("open", gets[#gets].reason)
        assert.is_true(put.index < gets[#gets].index)
    end)

    it("logs an unreachable phone rather than showing an error", function()
        fake_backend = fakes.backend(phone, { open_error = "not_found" })
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        sched.run()
        assert.are.equal(1, #history)
        assert.are.equal(0, #visible)
        assert.truthy(logged[#logged]:find("not_found", 1, true))
        assert.are.equal(KOSyncBLE.CLOSE_OPEN_TIMEOUT, fake_backend.opens[1].timeout)
    end)

    it("does not overwrite a device that is further on", function()
        phone.progress.DOC = { progress = "/body/p[9]", percentage = 0.60, device_id = "PHONE" }
        local plugin = reader("/body/p[3]")
        plugin:onCloseDocument()
        sched.run()
        assert.are.equal(0, #puts(phone))
        assert.are.equal(0, #visible)
    end)

    it("not when switched off, or while Wi-Fi is connected", function()
        reader("/body/p[3]", { push_on_close = false }):onCloseDocument()
        wifi = true
        reader("/body/p[3]"):onCloseDocument()
        sched.run()
        assert.are.equal(0, #fake_backend.opens)
        assert.are.equal(0, #history)
    end)

    it("cancels a running auto sync before pushing", function()
        local plugin, ui = reader("/body/p[3]", { pages = 1 })
        plugin:onPageUpdate()
        -- The page-turn push has been scheduled but not run.
        ui.progress = "/body/p[4]"
        plugin:onCloseDocument()
        sched.run()
        local p = puts(phone)
        assert.are.equal(1, #p)
        assert.are.equal("/body/p[4]", p[1].progress)
        assert.is_nil(plugin._task)
    end)
end)

describe("main push on sleep", function()
    local phone

    before_each(function()
        reset_world()
        phone = fakes.phone(sched)
        fake_backend = fakes.backend(phone)
    end)

    it("shows a message while it pushes, without Cancel", function()
        reader("/body/p[3]"):onSuspend()
        local p = puts(phone)
        assert.are.equal(1, #p)
        assert.are.equal("sleep", p[1].reason)
        assert.are.equal(1, #history)
        assert.are.equal("info", history[1].kind)
        assert.are.equal(SENDING, history[1].text)
        assert.are.equal(0, #visible)
        -- Once to show it before blocking, once to take it away.
        assert.are.equal(2, repaints)
    end)

    it("shows nothing when there is nothing to send", function()
        local plugin = reader("/body/p[3]")
        plugin.synced = "/body/p[3]"
        plugin:onSuspend()
        assert.are.equal(0, #history)
        assert.are.equal(0, #fake_backend.opens)
    end)
end)

describe("main pull on open and wake", function()
    local phone

    before_each(function()
        reset_world()
        phone = fakes.phone(sched)
        fake_backend = fakes.backend(phone)
    end)

    for _, case in ipairs{ { "open", "onReaderReady" }, { "wake", "onResume" } } do
        local trigger, event = case[1], case[2]

        it(trigger .. ": shows a message with Cancel while it checks", function()
            local plugin = reader("/body/p[3]")
            plugin[event](plugin)
            sched.run()
            local notice = of("dialog", history)
            assert.are.equal(1, #notice)
            assert.are.equal(CHECKING, notice[1].title)
            assert.are.equal("Cancel", notice[1].buttons[1][1].text)
            assert.are.equal(0, #visible)
            assert.are.equal(trigger, requests(phone, "get_progress")[1].reason)
        end)

        it(trigger .. ": says when it cannot connect to the phone", function()
            fake_backend = fakes.backend(phone, { open_error = "not_found" })
            local plugin = reader("/body/p[3]")
            plugin[event](plugin)
            sched.run()
            local infos = of("info", visible)
            assert.are.equal(1, #infos)
            assert.are.equal("Cannot connect to phone.", infos[1].text)
            assert.are.equal(0, #of("dialog", visible))
        end)
    end

    it("shows nothing more after Cancel", function()
        fake_backend = fakes.backend(phone, { open_error = "not_found" })
        local plugin = reader("/body/p[3]")
        plugin:onReaderReady()
        sched.run(1)
        of("dialog", visible)[1].buttons[1][1].callback()
        sched.run()
        assert.are.equal(0, #visible)
        assert.are.equal(1, #history)
    end)

    it("only logs a failure past the connection, such as a refused reader", function()
        phone.access = { "pending" }
        local plugin = reader("/body/p[3]")
        plugin:onReaderReady()
        sched.run()
        assert.are.equal(0, #visible)
        assert.truthy(logged[#logged]:find("access_pending", 1, true))
    end)

    it("swaps the message for the question when another device is further on", function()
        phone.progress.DOC = { progress = "/body/p[9]", percentage = 0.60, device_id = "PHONE" }
        local plugin = reader("/body/p[3]")
        plugin:onReaderReady()
        sched.run()
        assert.are.equal(1, #visible)
        assert.are.equal("confirm", visible[1].kind)
    end)
end)
