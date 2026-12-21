--[[--
Document keys: how a book is named on the sync server. Every device syncing
the same book must compute the same key, so this follows KOReader's kosync
plugin by default. To support another service's keys, add a strategy here.
--]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local md5 = require("ffi/sha2").md5
local util = require("util")
local _ = require("gettext")

local DocKey = {
    DEFAULT = "follow_kosync",
    -- kosync's CHECKSUM_METHOD values
    KOSYNC_BINARY = 0,
    KOSYNC_FILENAME = 1,
}

--- kosync's settings table, or {} when it has never been configured.
function DocKey.kosync_settings()
    local path = DataStorage:getSettingsDir() .. "/kosync.lua"
    local ok, settings = pcall(function()
        return LuaSettings:open(path):readSetting("settings")
    end)
    if ok and type(settings) == "table" then return settings end
    -- Older KOReader kept them in the main settings file.
    return G_reader_settings:readSetting("kosync") or {}
end

local function binary(ui)
    return ui.doc_settings:readSetting("partial_md5_checksum")
end

local function filename(ui)
    local file = ui.document and ui.document.file
    if not file then return nil end
    local _dir, name = util.splitFilePathName(file)
    if not name or name == "" then return nil end
    return md5(name)
end

DocKey.strategies = {
    {
        id = "follow_kosync",
        text = _("Same as Progress sync (kosync)"),
        key = function(ui)
            if DocKey.kosync_settings().checksum_method == DocKey.KOSYNC_FILENAME then
                return filename(ui)
            end
            return binary(ui)
        end,
    },
    { id = "binary", text = _("Binary (partial MD5 of the file)"), key = binary },
    { id = "filename", text = _("Filename (MD5 of the file name)"), key = filename },
}

function DocKey.get(id)
    for _i, s in ipairs(DocKey.strategies) do
        if s.id == id then return s end
    end
    return DocKey.strategies[1]
end

return DocKey
