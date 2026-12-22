-- Minimal busted-compatible runner, so the specs run with plain LuaJIT where
-- busted is not installed:  luajit spec/run.lua   (from koreader-plugin/)
-- With busted:              busted               (from koreader-plugin/, reads .busted)

local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "./"
package.path = here .. "../kosyncble.koplugin/?.lua;" .. here .. "?.lua;" .. package.path

local function deep_equal(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for k, v in pairs(a) do if not deep_equal(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end

local function show(v, depth)
    depth = depth or 0
    if type(v) ~= "table" or depth > 3 then
        return type(v) == "string" and string.format("%q", v) or tostring(v)
    end
    local parts = {}
    for k, x in pairs(v) do parts[#parts + 1] = tostring(k) .. "=" .. show(x, depth + 1) end
    table.sort(parts)
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function fail(msg) error(msg, 3) end

local A = setmetatable({}, { __call = function(_, v, msg, ...)
    if not v then error(msg or "assertion failed!", 2) end
    return v, msg, ...
end })
A.are = {
    same = function(e, a) if not deep_equal(e, a) then fail("expected " .. show(e) .. "\n     got " .. show(a)) end end,
    equal = function(e, a) if e ~= a then fail("expected " .. show(e) .. ", got " .. show(a)) end end,
}
A.same, A.equal = A.are.same, A.are.equal
A.is_true = function(v) if v ~= true then fail("expected true, got " .. show(v)) end end
A.is_false = function(v) if v ~= false then fail("expected false, got " .. show(v)) end end
A.is_nil = function(v) if v ~= nil then fail("expected nil, got " .. show(v)) end end
A.truthy = function(v) if not v then fail("expected truthy, got " .. show(v)) end end
A.falsy = function(v) if v then fail("expected falsy, got " .. show(v)) end end
A.has_error = function(fn) if pcall(fn) then fail("expected an error") end end
assert = A

local tests, stack = {}, {}
function describe(name, fn)
    stack[#stack + 1] = { name = name, before = {} }
    fn()
    stack[#stack] = nil
end
function before_each(fn) table.insert(stack[#stack].before, fn) end
function it(name, fn)
    local names, befores = {}, {}
    for _, d in ipairs(stack) do
        names[#names + 1] = d.name
        for _, b in ipairs(d.before) do befores[#befores + 1] = b end
    end
    names[#names + 1] = name
    tests[#tests + 1] = { name = table.concat(names, " "), fn = fn, before = befores }
end

local files = { ... }
if #files == 0 then
    files = { "framing_spec.lua", "task_spec.lua", "client_spec.lua", "ops_spec.lua", "autosync_spec.lua", "backends_spec.lua", "position_spec.lua", "main_spec.lua" }
    for i, f in ipairs(files) do files[i] = here .. f end
end
for _, f in ipairs(files) do dofile(f) end

local failed = 0
for _, t in ipairs(tests) do
    local ok, err = pcall(function()
        for _, b in ipairs(t.before) do b() end
        t.fn()
    end)
    if ok then
        io.write("ok    ", t.name, "\n")
    else
        failed = failed + 1
        io.write("FAIL  ", t.name, "\n      ", tostring(err), "\n")
    end
end
io.write(string.format("\n%d tests, %d failed\n", #tests, failed))
os.exit(failed == 0 and 0 or 1)
