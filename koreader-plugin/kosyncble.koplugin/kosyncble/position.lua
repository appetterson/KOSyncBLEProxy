--[[--
Which of two reading positions is further on. Pure, no KOReader.

Percentages are not comparable between devices: each works its own out from
its own layout (font, margins, screen, app), so a device a few pages behind
can report a higher percentage. So the position itself is placed in this
reader's layout when it can be: `here.pages_to(progress)` (set by main.lua)
returns how many pages from here to that position in the current layout,
positive when it is further on, or nil when it cannot tell (an xpointer from
another edition, say). Only then are percentages compared.
--]]

local Position = {}

local function round(p)
    return math.floor((tonumber(p) or 0) * 10000 + 0.5)
end

--- Where `remote` is relative to `here`: "ahead", "behind" or "same", then
-- the number of pages between them when known (always >= 0).
function Position.compare(remote, here)
    if remote.progress == here.progress then return "same", 0 end
    local pages = here.pages_to and here.pages_to(remote.progress)
    if type(pages) == "number" then
        if pages > 0 then return "ahead", pages end
        if pages < 0 then return "behind", -pages end
        return "same", 0
    end
    local r, h = round(remote.percentage), round(here.percentage)
    if r > h then return "ahead" end
    if r < h then return "behind" end
    return "same"
end

return Position
