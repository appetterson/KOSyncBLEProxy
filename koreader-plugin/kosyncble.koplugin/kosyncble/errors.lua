--[[--
Structured errors. Every failure the plugin expects is raised as a table with
a `code`, so the UI can turn it into a message and tests can match on it.

Codes in use:
  backend (link) errors: the GATT link's codes, e.g. not_found, busy,
      unavailable, pairing_failed (docs/gatt-link.md in kindle-hid-passthrough)
  link_closed           the link went away mid-session (`reason` says why)
  timeout               no response from the phone in time
  access_pending        the phone has not allowed this reader yet
  access_denied         the phone refused this reader
  status_<status>       the proxy answered with a non-ok status (protocol §3.6)
  cancelled             the user cancelled
--]]

local Errors = {}

local mt = {
    __tostring = function(e)
        if e.message and e.message ~= "" then
            return e.code .. ": " .. tostring(e.message)
        end
        return e.code
    end,
}

function Errors.new(code, message, extra)
    local e = { code = code, message = message }
    if extra then
        for k, v in pairs(extra) do e[k] = v end
    end
    return setmetatable(e, mt)
end

function Errors.raise(code, message, extra)
    error(Errors.new(code, message, extra), 0)
end

function Errors.is(e, code)
    return type(e) == "table" and getmetatable(e) == mt
        and (code == nil or e.code == code)
end

return Errors
