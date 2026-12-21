local Framing = require("kosyncble/framing")

describe("framing", function()
    local now
    local function clock() return now end
    before_each(function() now = 0 end)

    it("splits into chunks that fit and reassembles them", function()
        local payload = string.rep("abcdefghij", 10)
        local chunks = Framing.encode(0x1234, payload, 24)
        assert.are.equal(5, #chunks) -- 100 bytes / 20 per chunk
        for i, c in ipairs(chunks) do
            assert.truthy(#c <= 24)
            assert.are.same({ 0x12, 0x34, i - 1, i == #chunks and 1 or 0 }, { c:byte(1, 4) })
        end
        local r = Framing.reassembler(clock)
        for i = 1, 4 do assert.is_nil(r:push(chunks[i])) end
        assert.are.equal(payload, r:push(chunks[5]))
    end)

    it("sends an empty message as one LAST chunk", function()
        local chunks = Framing.encode(0, "", 24)
        assert.are.same({ string.char(0, 0, 0, 1) }, chunks)
    end)

    it("interleaves messages by msg_id", function()
        local a = Framing.encode(1, "aaaaaaaaaaaa", 10) -- 2 chunks
        local b = Framing.encode(2, "bbbb", 10)
        local r = Framing.reassembler(clock)
        assert.is_nil(r:push(a[1]))
        assert.are.equal("bbbb", r:push(b[1]))
        assert.are.equal("aaaaaaaaaaaa", r:push(a[2]))
    end)

    it("discards a message whose chunks arrive out of order", function()
        local c = Framing.encode(7, string.rep("x", 30), 14) -- 3 chunks
        local r = Framing.reassembler(clock)
        r:push(c[1])
        assert.is_nil(r:push(c[3]))
        assert.is_nil(r:push(c[2]))
    end)

    it("drops a message not completed within 10 seconds", function()
        local c = Framing.encode(7, string.rep("x", 12), 10)
        local r = Framing.reassembler(clock)
        r:push(c[1])
        now = 11
        assert.is_nil(r:push(c[2]))
    end)

    it("refuses messages over the size limit", function()
        assert.has_error(function() Framing.encode(1, string.rep("x", 4097), 512) end)
    end)
end)
