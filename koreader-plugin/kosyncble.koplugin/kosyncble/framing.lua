--[[--
Chunk framing of the proxy protocol (docs/protocol.md §2).

Each chunk is: msg_id (2 bytes, big-endian), seq (1 byte), flags (1 byte,
bit 0 = LAST), then payload bytes of the UTF-8 JSON message.
--]]

local Framing = {
    HEADER = 4,
    MAX_MESSAGE = 4096,
    MAX_CHUNKS = 256,
    REASSEMBLY_TIMEOUT = 10,
    FLAG_LAST = 1,
}

local floor = math.floor

--- Split one message into chunks of at most max_chunk bytes each.
function Framing.encode(msg_id, payload, max_chunk)
    local room = max_chunk - Framing.HEADER
    assert(room > 0, "max_chunk too small")
    assert(#payload <= Framing.MAX_MESSAGE, "message too large")
    local count = math.max(1, math.ceil(#payload / room))
    assert(count <= Framing.MAX_CHUNKS, "too many chunks")
    local hi, lo = floor(msg_id / 256) % 256, msg_id % 256
    local chunks = {}
    for seq = 0, count - 1 do
        local flags = (seq == count - 1) and Framing.FLAG_LAST or 0
        chunks[#chunks + 1] = string.char(hi, lo, seq, flags)
            .. payload:sub(seq * room + 1, (seq + 1) * room)
    end
    return chunks
end

--- Reassembles incoming chunks into messages, discarding broken ones.
local Reassembler = {}
Reassembler.__index = Reassembler

function Framing.reassembler(clock)
    return setmetatable({ clock = clock, pending = {} }, Reassembler)
end

function Reassembler:_expire()
    local now = self.clock()
    for id, entry in pairs(self.pending) do
        if now - entry.started > Framing.REASSEMBLY_TIMEOUT then
            self.pending[id] = nil
        end
    end
end

--- Feed one chunk. Returns the payload when it completes a message.
function Reassembler:push(chunk)
    self:_expire()
    if #chunk < Framing.HEADER then return nil end
    local hi, lo, seq, flags = chunk:byte(1, 4)
    local id = hi * 256 + lo
    local entry = self.pending[id]
    if seq == 0 then
        entry = { next = 0, parts = {}, size = 0, started = self.clock() }
        self.pending[id] = entry
    elseif not entry or seq ~= entry.next then
        self.pending[id] = nil
        return nil
    end
    local part = chunk:sub(Framing.HEADER + 1)
    entry.size = entry.size + #part
    if entry.size > Framing.MAX_MESSAGE then
        self.pending[id] = nil
        return nil
    end
    entry.parts[#entry.parts + 1] = part
    entry.next = seq + 1
    if flags % 2 == Framing.FLAG_LAST then
        self.pending[id] = nil
        return table.concat(entry.parts)
    end
    return nil
end

return Framing
