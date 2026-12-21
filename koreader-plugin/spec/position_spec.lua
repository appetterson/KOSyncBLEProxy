local Position = require("kosyncble/position")

-- A reader layout where "/p[N]" is on page N.
local function here_at(progress, percentage)
    return {
        progress = progress,
        percentage = percentage,
        pages_to = function(to)
            local a, b = progress:match("%[(%d+)%]"), to:match("%[(%d+)%]")
            if not a or not b then return nil end
            return tonumber(b) - tonumber(a)
        end,
    }
end

describe("position", function()
    it("same position is the same, whatever the percentages", function()
        assert.are.same({ "same", 0 },
            { Position.compare({ progress = "/p[5]", percentage = 0.9 }, here_at("/p[5]", 0.4)) })
    end)

    it("trusts this reader's pages over a higher remote percentage", function()
        -- The other device lays the book out differently: 4 pages behind
        -- here, but its percentage is higher.
        assert.are.same({ "behind", 4 },
            { Position.compare({ progress = "/p[46]", percentage = 0.43 }, here_at("/p[50]", 0.42)) })
    end)

    it("trusts this reader's pages over a lower remote percentage", function()
        assert.are.same({ "ahead", 12 },
            { Position.compare({ progress = "/p[62]", percentage = 0.41 }, here_at("/p[50]", 0.42)) })
    end)

    it("the same page is the same", function()
        local here = here_at("/p[50]", 0.42)
        here.pages_to = function() return 0 end
        assert.are.same({ "same", 0 },
            { Position.compare({ progress = "/p[50]/text().3", percentage = 0.5 }, here) })
    end)

    it("falls back to percentages when the position cannot be placed", function()
        local here = here_at("/p[50]", 0.42)
        assert.are.same({ "ahead" }, { Position.compare({ progress = "?", percentage = 0.5 }, here) })
        assert.are.same({ "behind" }, { Position.compare({ progress = "?", percentage = 0.3 }, here) })
        assert.are.same({ "same" }, { Position.compare({ progress = "?", percentage = 0.42001 }, here) })
    end)

    it("falls back to percentages without pages_to", function()
        assert.are.same({ "ahead" },
            { Position.compare({ progress = "/p[1]", percentage = 0.5 }, { progress = "/p[9]", percentage = 0.4 }) })
    end)
end)
