--[[--
Sync KOReader reading progress over Bluetooth Low Energy, through the
KOSync BLE Proxy app on a phone (docs/protocol.md in KOSyncBLEProxy).

Layers, bottom up:
  kosyncble/backends/*   one per Bluetooth stack: opens a GATT link to the phone
  kosyncble/client.lua   the proxy protocol over any link
  kosyncble/ops.lua      pair / pull / push, without UI
  kosyncble/autosync.lua when to push and pull on its own
  kosyncble/position.lua which of two reading positions is further on
  main.lua               menus, dialogs and reader events

@module koplugin.kosyncble
--]]

-- KOReader only puts this plugin's folder on package.path while it loads
-- main.lua, so every module of the plugin is required here, up front.
local AutoSync = require("kosyncble/autosync")
local Backends = require("kosyncble/backends/init")
local DocKey = require("kosyncble/dockey")
local Errors = require("kosyncble/errors")
local Ops = require("kosyncble/ops")
local Position = require("kosyncble/position")
local Task = require("kosyncble/task")

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Math = require("optmath")
local NetworkMgr = require("ui/network/manager")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")
local T = require("ffi/util").template
local _ = require("gettext")
local N_ = _.ngettext

local KOSyncBLE = WidgetContainer:extend{
    name = "kosyncble",
    is_doc_only = false,
    settings_file = DataStorage:getSettingsDir() .. "/kosyncble.lua",
    -- Give the Bluetooth stack time to come back after waking.
    WAKE_DELAY = 3,
    -- Let the book finish opening and painting first.
    OPEN_DELAY = 1,
    -- How long a pull on open or wake waits for Bluetooth to be available.
    -- On some Kindles the Bluetooth daemon takes a while to restart it after waking.
    PULL_WAIT = 60,
    -- The push on sleep blocks KOReader, so it gets less time than usual.
    SLEEP_OPEN_TIMEOUT = 10,
    SLEEP_TIMEOUT = 15,
    -- Bluetooth is already up when a book closes, so the push on close
    -- gets less time still.
    CLOSE_OPEN_TIMEOUT = 5,
    CLOSE_TIMEOUT = 8,
}

function KOSyncBLE:init()
    self.settings = LuaSettings:open(self.settings_file)
    self.pages = AutoSync.counter()
    -- The position last known to match the server, to skip needless pushes.
    self.synced = nil
    self.ui.menu:registerToMainMenu(self)
end

------------------------------------------------------------------------------
-- Settings
------------------------------------------------------------------------------

function KOSyncBLE:docKeyId()
    return self.settings:readSetting("doc_key", DocKey.DEFAULT)
end

function KOSyncBLE:setDocKeyId(id)
    self.settings:saveSetting("doc_key", id)
    self.settings:flush()
end

function KOSyncBLE:label(address)
    local labels = self.settings:readSetting("labels") or {}
    return labels[address]
end

function KOSyncBLE:setLabel(address, label)
    local labels = self.settings:readSetting("labels") or {}
    labels[address] = (label and label ~= "") and label or nil
    self.settings:saveSetting("labels", labels)
    self.settings:flush()
end

function KOSyncBLE:phoneName(address)
    local label = self:label(address)
    if label then return T("%1 (%2)", label, address) end
    return address
end

function KOSyncBLE:autoOptions()
    return AutoSync.options(self.settings:readSetting("auto_sync"))
end

function KOSyncBLE:setAutoOption(key, value)
    local stored = self.settings:readSetting("auto_sync") or {}
    stored[key] = value
    self.settings:saveSetting("auto_sync", stored)
    self.settings:flush()
end

------------------------------------------------------------------------------
-- Reader state
------------------------------------------------------------------------------

function KOSyncBLE:env(backend)
    local kosync = DocKey.kosync_settings()
    return {
        backend = backend,
        json = rapidjson,
        clock = socket.gettime,
        device = kosync.kosync_hostname or Device.model,
        device_id = G_reader_settings:readSetting("device_id"),
    }
end

function KOSyncBLE:inBook()
    return self.ui.document ~= nil
end

--- Where the reader is now. reason says why a pull or push is being made
-- (one of Ops.REASONS); the phone shows it in its activity log.
function KOSyncBLE:here(reason)
    local ui = self.ui
    local nav = ui.document.info.has_pages and ui.paging or ui.rolling
    local here = {
        document = DocKey.get(self:docKeyId()).key(ui),
        progress = nav:getLastProgress(),
        percentage = Math.roundPercent(nav:getLastPercent()),
        title = self:bookTitle(),
        reason = reason,
    }
    here.pages_to = function(progress) return self:pagesBetween(here.progress, progress) end
    return here
end

--- The book's title as KOReader shows it, for the phone's activity log.
function KOSyncBLE:bookTitle()
    local ok, title = pcall(function()
        local props = self.ui.doc_props
        if props and props.display_title then return props.display_title end
        local meta = self.ui.document:getProps()
        if meta and meta.title and meta.title ~= "" then return meta.title end
        return self.ui.document.file:match("([^/]+)$")
    end)
    if ok and type(title) == "string" and title ~= "" then return title end
    return nil
end

--- Pages from position `from` to position `to` in this reader's layout,
-- positive when `to` is further on. Nil when either cannot be placed, such
-- as an xpointer from another edition of the book: callers then fall back
-- to percentages (kosyncble/position.lua).
function KOSyncBLE:pagesBetween(from, to)
    local doc = self.ui and self.ui.document
    if not doc then return nil end
    local ok, pages = pcall(function()
        local a, b
        if doc.info.has_pages then
            a, b = tonumber(from), tonumber(to)
        else
            local function page(xp)
                if type(xp) ~= "string" or xp:sub(1, 1) ~= "/"
                        or not doc:isXPointerInDocument(xp) then
                    return nil
                end
                return doc:getPageFromXPointer(xp)
            end
            a, b = page(from), page(to)
        end
        if not a or not b or a < 1 or b < 1 then return nil end
        return b - a
    end)
    if ok then return pages end
    logger.info("KOSyncBLE: cannot place position:", tostring(pages))
    return nil
end

--- "4 pages ahead of you", or "further on than you" when the distance is
-- not known.
local function distance(where, pages)
    if where == "ahead" then
        if pages then return T(N_("1 page ahead of you", "%1 pages ahead of you", pages), pages) end
        return _("further on than you")
    end
    if pages then return T(N_("1 page behind you", "%1 pages behind you", pages), pages) end
    return _("behind you")
end

function KOSyncBLE:goTo(progress)
    if self.ui.document.info.has_pages then
        self.ui:handleEvent(Event:new("GotoPage", tonumber(progress)))
    else
        self.ui:handleEvent(Event:new("GotoXPointer", progress))
    end
end

------------------------------------------------------------------------------
-- Running operations
------------------------------------------------------------------------------

local function info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local ERROR_TEXT = {
    -- From the Bluetooth backend (GATT link codes)
    not_found = _("No paired phone found. Check that KOSync BLE Proxy is switched on and the phone is nearby."),
    connect_failed = _("Could not connect to the phone. Try again."),
    pairing_failed = _("Pairing failed. If the phone was paired before, remove it here and forget this reader in the phone's Bluetooth settings, then pair again."),
    service_missing = _("The phone is not running KOSync BLE Proxy."),
    characteristic_missing = _("The phone's KOSync BLE Proxy is not compatible with this plugin."),
    busy = _("Bluetooth is busy with another session. Try again in a moment."),
    unavailable = _("Bluetooth is not available right now."),
    write_failed = _("Sending to the phone failed. Try again."),
    link_closed = _("The connection to the phone was lost."),
    timeout = _("The phone did not answer in time."),
    pairing_unsupported = _("This Bluetooth backend cannot pair from KOReader. Pair in its own settings."),
    -- From hello
    access_pending = _("The phone has not allowed this reader yet. Allow it in KOSync BLE Proxy's notification or its Known readers list."),
    access_denied = _("The phone refused this reader. Allow it in KOSync BLE Proxy's Known readers list."),
    -- Proxy statuses (protocol §3.6)
    status_offline = _("The phone could not reach the sync server."),
    status_auth_failed = _("The sync server rejected the phone's account. Check the Server tab in KOSync BLE Proxy."),
    status_server_error = _("The sync server had an error."),
    status_not_allowed = _("The phone has not allowed this reader yet. Allow it in KOSync BLE Proxy."),
    status_bad_request = _("The phone rejected the request."),
    status_unsupported_version = _("KOSync BLE Proxy on the phone does not support this plugin's protocol version."),
}

function KOSyncBLE:showError(err)
    if Errors.is(err, "cancelled") then return end
    logger.warn("KOSyncBLE:", tostring(err))
    local text = Errors.is(err) and ERROR_TEXT[err.code]
    if not text then
        text = T(_("Phone sync failed: %1"), tostring(err))
    end
    info(text)
end

function KOSyncBLE:closeProgress()
    local widget = self._progress
    self._progress = nil
    if widget then UIManager:close(widget) end
end

--- Show what the running task is doing. Tapping the message cancels it.
function KOSyncBLE:showProgress(text)
    self:closeProgress()
    local task = self._task
    local widget
    widget = InfoMessage:new{
        text = text .. "\n\n" .. _("Tap to cancel."),
        dismiss_callback = function()
            if self._progress == widget then
                self._progress = nil
                if task then task:cancel() end
            end
        end,
    }
    self._progress = widget
    UIManager:show(widget)
end

--- A message with a Cancel button, for an auto sync the reader is shown.
-- Modal, so it stays above the file browser or the next book, which a push
-- on close outlives.
local function showNotice(text, on_cancel)
    local dialog = ButtonDialog:new{
        title = text,
        title_align = "center",
        dismissable = false,
        modal = true,
        buttons = {{{ text = _("Cancel"), callback = on_cancel }}},
    }
    UIManager:show(dialog)
    return dialog
end

-- The errors that mean the phone could not be reached at all.
local UNREACHABLE = {
    not_found = true, connect_failed = true, timeout = true,
    unavailable = true, link_closed = true,
}

-- Running tasks that outlive the reader that started them (opts.detached),
-- such as a push on close, oldest first. Every instance of the plugin sees
-- them, so any other task waits for them rather than fight them for the
-- Bluetooth link, and each waits for those started before it.
local detached = {}

--- Run fn(task, env) as a task on the first available backend.
-- opts.quiet is for auto sync: errors only logged, and it gives way to any
-- other task. A sync the user asked for cancels a quiet one. opts.wait is
-- how long a quiet task waits for Bluetooth to be available, such as while
-- it comes back after waking. opts.on_finish() runs at the end, whatever
-- the outcome.
-- For quiet tasks only: opts.notice is a message to show while it runs, with
-- a Cancel button. opts.on_error(err) runs on a failure other than a cancel.
-- opts.detached keeps it running after this reader closes. opts.timeout
-- cancels it after that many seconds.
function KOSyncBLE:run(text, fn, on_result, opts)
    opts = opts or {}
    local quiet = opts.quiet
    local finish = opts.on_finish or function() end
    if self._task and not opts.detached then
        if quiet then return end
        if not self._task_quiet then
            info(_("A phone sync is already running."), 3)
            return
        end
        self._task:cancel()
        self._task = nil
    end
    local task
    local function waitTurn(t)
        while detached[1] and detached[1] ~= task do t:sleep(0.5) end
    end
    local body
    if quiet then
        -- Finding Bluetooth may take a while, so it happens inside the task.
        body = function(t)
            waitTurn(t)
            local started = socket.gettime()
            local backend = Backends.wait(t, socket.gettime, opts.wait or 0)
            local waited = socket.gettime() - started
            if waited >= Backends.POLL then
                logger.info(string.format("KOSyncBLE: Bluetooth available after %.0f s", waited))
            end
            return fn(t, self:env(backend))
        end
    else
        local backend, reasons = Backends.detect()
        if not backend then
            info(table.concat(reasons, "\n\n"))
            return
        end
        local env = self:env(backend)
        body = function(t)
            waitTurn(t)
            return fn(t, env)
        end
    end
    local notice
    local function expire() task:cancel() end
    task = Task.new(body, {
        schedule = function(delay, cb) UIManager:scheduleIn(delay, cb) end,
        unschedule = function(cb) UIManager:unschedule(cb) end,
        on_done = function(ok, result)
            -- A cancelled task may end after another has taken its place.
            if self._task == task then
                self._task = nil
                self._task_quiet = nil
            end
            for i, d in ipairs(detached) do
                if d == task then table.remove(detached, i) break end
            end
            if opts.timeout then UIManager:unschedule(expire) end
            if notice then UIManager:close(notice) end
            if not quiet then self:closeProgress() end
            if ok then
                on_result(result)
            elseif quiet then
                logger.info("KOSyncBLE: auto sync failed:", tostring(result))
                if opts.on_error and not Errors.is(result, "cancelled") then
                    opts.on_error(result)
                end
            else
                self:showError(result)
            end
            finish()
        end,
    })
    if opts.detached then
        table.insert(detached, task)
    else
        self._task = task
        self._task_quiet = quiet
    end
    if opts.timeout then UIManager:scheduleIn(opts.timeout, expire) end
    if not quiet then self:showProgress(text) end
    if quiet and opts.notice then
        notice = showNotice(opts.notice, function() task:cancel() end)
    end
    -- Let the page or the message paint before the first step connects.
    UIManager:scheduleIn(0.1, function() task:start() end)
end

------------------------------------------------------------------------------
-- Pull / push
------------------------------------------------------------------------------

local function describe(remote)
    local ts = tonumber(remote.timestamp)
    local when = ts and os.date("%Y-%m-%d %H:%M", ts)
    local pct = Math.round((tonumber(remote.percentage) or 0) * 100)
    local device = type(remote.device) == "string" and remote.device or _("unknown device")
    if when then
        return T(_("%1% from '%2', %3"), pct, device, when)
    end
    return T(_("%1% from '%2'"), pct, device)
end

function KOSyncBLE:pullProgress()
    local here = self:here("manual")
    if not here.document then
        info(_("This document has no sync key yet. Try again after it has finished opening."))
        return
    end
    self:run(_("Getting progress from the phone…"), function(task, env)
        return { remote = Ops.fetch(task, env, here.document, here) }
    end, function(result)
        local remote = result.remote
        local decision, where, pages = Ops.pull_decision(remote, self:here())
        if decision == "not_found" then
            info(_("No progress found for this document."), 3)
        elseif decision == "up_to_date" then
            info(_("Already up to date."), 3)
        else
            UIManager:show(ConfirmBox:new{
                text = T(_("Go to the synced position?\n\n%1\n\nIt is %2."),
                    describe(remote), distance(where, pages)),
                ok_text = _("Go"),
                ok_callback = function()
                    self:goTo(remote.progress)
                    self.synced = remote.progress
                end,
            })
        end
    end)
end

function KOSyncBLE:pushProgress(force)
    local here = self:here("manual")
    if not here.document then
        info(_("This document has no sync key yet. Try again after it has finished opening."))
        return
    end
    self:run(_("Sending progress to the phone…"), function(task, env)
        return Ops.push(task, env, here, force)
    end, function(result)
        if result.confirm then
            local _where, pages = Position.compare(result.confirm, here)
            UIManager:show(ConfirmBox:new{
                text = T(_("Another device is further ahead:\n\n%1\n\nIt is %2. Overwrite it with %3%?"),
                    describe(result.confirm), distance("ahead", pages),
                    Math.round(here.percentage * 100)),
                ok_text = _("Overwrite"),
                ok_callback = function() self:pushProgress(true) end,
            })
        else
            self:pushed(here)
            if result.queued then
                info(_("The phone is offline. It will send the progress when it is back online."), 4)
            else
                info(T(_("Progress pushed (%1%)."), Math.round(here.percentage * 100)), 3)
            end
        end
    end)
end

function KOSyncBLE:pushed(here)
    self.synced = here.progress
    self.pages:reset()
end

------------------------------------------------------------------------------
-- Auto sync
------------------------------------------------------------------------------

local function wifiConnected()
    local ok, on = pcall(function() return NetworkMgr:isConnected() end)
    return ok and on and true or false
end

function KOSyncBLE:autoAllowed(trigger)
    return AutoSync.allowed(self:autoOptions(), trigger, wifiConnected())
end

--- What to do with an automatic push's result. It never overwrites a
-- device that is further on: that waits for a pull or a manual push.
function KOSyncBLE:autoPushed(here, result)
    if result.confirm then
        logger.info("KOSyncBLE: auto push skipped, another device is further on:",
            describe(result.confirm))
        return
    end
    self:pushed(here)
end

function KOSyncBLE:autoPush()
    local here = self:here("pages")
    if not here.document then return end
    if here.progress == self.synced then
        self.pages:reset()
        return
    end
    self:run(nil, function(task, env)
        return Ops.push(task, env, here, false)
    end, function(result)
        self:autoPushed(here, result)
    end, {
        quiet = true,
        -- Count afresh after a failure too, so a phone out of range is not
        -- searched for on every page turn.
        on_finish = function() self.pages:reset() end,
    })
end

function KOSyncBLE:autoPull(trigger, wait)
    local here = self:here(trigger)
    if not here.document then return end
    self:run(nil, function(task, env)
        return { remote = Ops.fetch(task, env, here.document, here), device_id = env.device_id }
    end, function(result)
        if not self:inBook() then return end
        local remote = result.remote
        local decision, pages = AutoSync.pull_decision(remote, self:here(), result.device_id)
        if decision == "forward" then
            self:askForward(remote, pages)
        end
    end, {
        quiet = true,
        wait = wait,
        notice = _("Checking with phone for latest position…"),
        on_error = function(err)
            if Errors.is(err) and UNREACHABLE[err.code] then
                info(_("Cannot connect to phone."), 3)
            end
        end,
    })
end

function KOSyncBLE:closeForward()
    if self._forward_box then
        UIManager:close(self._forward_box)
        self._forward_box = nil
    end
end

--- Ask whether to move to a position another device has reached. A "no" is
-- not remembered: the next pull asks again, in case it was a mistap.
function KOSyncBLE:askForward(remote, pages)
    self:closeForward()
    local box
    box = ConfirmBox:new{
        text = T(_("Another device is further on:\n\n%1\n\nIt is %2. Go there?"),
            describe(remote), distance("ahead", pages)),
        ok_text = _("Go"),
        cancel_text = _("Stay"),
        ok_callback = function()
            if self._forward_box == box then self._forward_box = nil end
            if not self:inBook() then return end
            self:goTo(remote.progress)
            self.synced = remote.progress
        end,
        cancel_callback = function()
            if self._forward_box == box then self._forward_box = nil end
        end,
    }
    self._forward_box = box
    UIManager:show(box)
end

--- Push before the reader sleeps. KOReader stops once this returns, so the
-- push runs to the end here, blocking, within SLEEP_TIMEOUT. The message
-- has no Cancel button: KOReader ignores taps once it is going to sleep.
function KOSyncBLE:pushOnSleep()
    local here = self:here("sleep")
    if not here.document or here.progress == self.synced then return end
    local backend, reasons = Backends.detect()
    if not backend then
        logger.info("KOSyncBLE: push on sleep skipped:", table.concat(reasons, " "))
        return
    end
    local env = self:env(backend)
    env.open_timeout = self.SLEEP_OPEN_TIMEOUT
    local message = InfoMessage:new{ text = _("Sending latest position to phone…") }
    UIManager:show(message)
    -- Nothing paints while this blocks, so paint now.
    UIManager:forceRePaint()
    local ok, result = Task.run_sync(function(task)
        return Ops.push(task, env, here, false)
    end, { clock = socket.gettime, sleep = socket.sleep, timeout = self.SLEEP_TIMEOUT })
    UIManager:close(message)
    UIManager:forceRePaint()
    if ok then
        self:autoPushed(here, result)
    else
        logger.info("KOSyncBLE: push on sleep failed:", tostring(result))
    end
end

--- Push as the book closes. The push outlives this reader: it carries on
-- in the file browser or the next book, whose own syncs wait for it.
function KOSyncBLE:pushOnClose()
    local here = self:here("close")
    if not here.document or here.progress == self.synced then return end
    self:run(nil, function(task, env)
        env.open_timeout = self.CLOSE_OPEN_TIMEOUT
        return Ops.push(task, env, here, false)
    end, function(result)
        self:autoPushed(here, result)
    end, {
        quiet = true,
        detached = true,
        timeout = self.CLOSE_TIMEOUT,
        notice = _("Sending latest position to phone…"),
    })
end

--- Stop whatever this reader is running or waiting to run.
function KOSyncBLE:stopAll()
    self:cancelPendingPull()
    -- An unanswered question is stale by then; a later pull asks afresh.
    self:closeForward()
    if self._task then self._task:cancel() end
    self._task, self._task_quiet = nil, nil
    self:closeProgress()
end

function KOSyncBLE:cancelPendingPull()
    if self._pending_pull then
        UIManager:unschedule(self._pending_pull)
        self._pending_pull = nil
    end
end

--- Pull for `trigger` ("open" or "wake") after `delay` seconds, if its
-- option is on.
function KOSyncBLE:schedulePull(trigger, delay)
    self:cancelPendingPull()
    local opts = self:autoOptions()
    local option = trigger == "open" and "pull_on_open" or "pull_on_wake"
    if not self:inBook() or not (opts.enabled and opts[option]) then return end
    self._pending_pull = function()
        self._pending_pull = nil
        -- Wi-Fi may have connected while waiting, so check now.
        if self:inBook() and self:autoAllowed(trigger) then self:autoPull(trigger, self.PULL_WAIT) end
    end
    UIManager:scheduleIn(delay, self._pending_pull)
end

function KOSyncBLE:onReaderReady()
    self:schedulePull("open", self.OPEN_DELAY)
end

function KOSyncBLE:onPageUpdate()
    if not self:inBook() then return end
    local opts = self:autoOptions()
    if not (opts.enabled and opts.push_on_pages) then return end
    if not self.pages:turn(opts.pages) then return end
    if AutoSync.allowed(opts, "pages", wifiConnected()) then
        self:autoPush()
    else
        self.pages:reset()
    end
end

function KOSyncBLE:onSuspend()
    self:stopAll()
    if self:inBook() and self:autoAllowed("sleep") then
        self:pushOnSleep()
    end
end

--- ReaderUI sends CloseDocument before it tears the document down, both on
-- closing a book and on switching to another one.
function KOSyncBLE:onCloseDocument()
    self:stopAll()
    if self:inBook() and self:autoAllowed("close") then
        self:pushOnClose()
    end
end

function KOSyncBLE:onResume()
    self:schedulePull("wake", self.WAKE_DELAY)
end

------------------------------------------------------------------------------
-- Phones
------------------------------------------------------------------------------

function KOSyncBLE:askLabel(address)
    local dialog
    dialog = InputDialog:new{
        title = T(_("Name for %1"), address),
        input = self:label(address) or _("Phone"),
        buttons = {{
            {
                text = _("Skip"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    self:setLabel(address, dialog:getInputText())
                    UIManager:close(dialog)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function KOSyncBLE:pairPhone()
    self:run(_("Looking for the phone…\n\nOpen KOSync BLE Proxy on the phone and switch it on, then accept the pairing request when it appears."),
        function(task, env)
            return Ops.pair(task, env, function(stage)
                if stage == "allow" then
                    self:showProgress(_("Paired. Now allow this reader in KOSync BLE Proxy's notification on the phone."))
                end
            end)
        end,
        function(result)
            local text
            if result.access == "allowed" then
                text = result.newly_paired
                    and T(_("Paired with %1."), result.peer)
                    or T(_("Already paired with %1."), result.peer)
            elseif result.access == "pending" then
                text = T(_("Paired with %1, but the phone has not allowed this reader yet. Allow it in KOSync BLE Proxy before syncing."), result.peer)
            else
                text = T(_("Paired with %1, but the phone refused this reader. Allow it in KOSync BLE Proxy's Known readers list."), result.peer)
            end
            UIManager:show(InfoMessage:new{
                text = text,
                dismiss_callback = function() self:askLabel(result.peer) end,
            })
        end)
end

--- The first backend that can manage bonds, with its peer list.
local function bondManager()
    local reason
    for _i, Backend in ipairs(Backends.list) do
        local backend = Backend.new()
        if backend.list_peers then
            local peers, err = backend:list_peers()
            if peers then return backend, peers end
            reason = err
        end
    end
    return nil, reason or _("No Bluetooth backend here can list paired phones.")
end

function KOSyncBLE:removePhone(backend, address)
    UIManager:show(ConfirmBox:new{
        text = T(_("Remove %1?\n\nAlso forget this reader in the phone's Bluetooth settings, or pairing again may fail."),
            self:phoneName(address)),
        ok_text = _("Remove"),
        ok_callback = function()
            local ok, err = backend:forget(address)
            if ok then
                self:setLabel(address, nil)
                info(T(_("Removed %1."), address), 3)
            else
                info(T(_("Could not remove %1: %2"), address, tostring(err)))
            end
        end,
    })
end

function KOSyncBLE:phoneMenu()
    local backend, peers = bondManager()
    if not backend then
        return {{ text = peers, enabled = false }}
    end
    if #peers == 0 then
        return {{ text = _("No phones paired."), enabled = false }}
    end
    local items = {}
    for _i, address in ipairs(peers) do
        local item = {
            text = self:phoneName(address),
            sub_item_table = {
                {
                    text = _("Rename"),
                    callback = function() self:askLabel(address) end,
                },
            },
        }
        if backend.forget then
            table.insert(item.sub_item_table, {
                text = _("Remove"),
                callback = function() self:removePhone(backend, address) end,
            })
        end
        items[#items + 1] = item
    end
    return items
end

function KOSyncBLE:docKeyMenu()
    local items = {}
    for _i, strategy in ipairs(DocKey.strategies) do
        items[#items + 1] = {
            text = strategy.text,
            radio = true,
            checked_func = function() return self:docKeyId() == strategy.id end,
            callback = function() self:setDocKeyId(strategy.id) end,
        }
    end
    return items
end

function KOSyncBLE:askPages(touchmenu)
    UIManager:show(SpinWidget:new{
        title_text = _("Pages between pushes"),
        value = self:autoOptions().pages,
        value_min = 1,
        value_max = AutoSync.PAGES_MAX,
        default_value = AutoSync.DEFAULTS.pages,
        ok_text = _("Set"),
        callback = function(spin)
            self:setAutoOption("pages", spin.value)
            self.pages:reset()
            if touchmenu then touchmenu:updateItems() end
        end,
    })
end

function KOSyncBLE:autoSyncMenu()
    local function opt(key) return self:autoOptions()[key] end
    local function enabled() return opt("enabled") end
    local function toggle(key, text, help)
        return {
            text = text,
            help_text = help,
            enabled_func = key ~= "enabled" and enabled or nil,
            checked_func = function() return opt(key) end,
            callback = function() self:setAutoOption(key, not opt(key)) end,
            keep_menu_open = true,
        }
    end
    local master = toggle("enabled", _("Auto sync"),
        _("Push and pull progress without being asked. Auto sync never asks: it does not overwrite another device that is further on, and only moves forward."))
    master.separator = true
    return {
        master,
        toggle("no_wifi_only", _("Only when Wi-Fi is disconnected"),
            _("Skip auto sync while Wi-Fi is connected, when KOReader's own Progress sync can reach the server.")),
        toggle("push_on_pages", _("Push on page turns"),
            _("Push progress every few page turns while reading.")),
        {
            text_func = function()
                return T(_("Pages between pushes: %1"), opt("pages"))
            end,
            enabled_func = function() return enabled() and opt("push_on_pages") end,
            keep_menu_open = true,
            callback = function(touchmenu) self:askPages(touchmenu) end,
        },
        toggle("pull_on_open", _("Pull on open"),
            _("When a book opens, offer to move forward if another device is further on.")),
        toggle("pull_on_wake", _("Pull on wake"),
            _("When the reader wakes, offer to move forward if another device is further on.")),
        toggle("push_on_sleep", _("Push on sleep"),
            T(_("Push progress as the reader goes to sleep. The reader waits up to %1 seconds for the phone."),
                self.SLEEP_TIMEOUT)),
        toggle("push_on_close", _("Push on close"),
            T(_("Push progress as a book is closed, or another one opened. It tries for up to %1 seconds and can be cancelled."),
                self.CLOSE_TIMEOUT)),
    }
end

function KOSyncBLE:addToMainMenu(menu_items)
    local in_book = function() return self.ui.document ~= nil end
    menu_items.kosyncble = {
        text = _("Progress sync (BLE)"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Push progress to phone"),
                enabled_func = in_book,
                callback = function() self:pushProgress(false) end,
            },
            {
                text = _("Pull progress from phone"),
                enabled_func = in_book,
                callback = function() self:pullProgress() end,
            },
            {
                text = _("Auto sync"),
                sub_item_table_func = function() return self:autoSyncMenu() end,
                separator = true,
            },
            {
                text = _("Pair phone"),
                callback = function() self:pairPhone() end,
            },
            {
                text = _("Paired phones"),
                sub_item_table_func = function() return self:phoneMenu() end,
            },
            {
                text = _("Document key"),
                sub_item_table_func = function() return self:docKeyMenu() end,
            },
        },
    }
end

function KOSyncBLE:onCloseWidget()
    self:cancelPendingPull()
    if self._task then self._task:cancel() end
    self:closeProgress()
    self:closeForward()
end

return KOSyncBLE
