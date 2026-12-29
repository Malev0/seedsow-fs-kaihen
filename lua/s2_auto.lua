-- s2_auto.lua — runtime cost learning and delta auditing
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- The exploit must not depend on absolute allocator values. Everything here is
-- either learned from operations the chain already performs, or checked against
-- a structural expectation that comes from FS's object layout rather than from a
-- particular console or game edition.
--
-- Why this exists: the entry free-byte count, the content-storage cost and the
-- FS object population all vary by console, save state and edition (upstream
-- itself notes cmd 200 is 7440 on Demo and 8224 on Retail). The only values safe
-- to assert are deltas measured in this session, and the two object sizes that
-- are firmware properties (cmd 400 = 0x20, cmd 1200 = 0xD0).
--
-- Deliberately no filesystem traffic: every observation is taken from an
-- operation the chain was going to perform anyway, so enabling this cannot
-- change the heap state the groomer sees.

local M = {}

local str_format = string.format
local tbl_concat = table.concat

M.VERSION = "0.1"

-- Firmware-level object sizes. These matched the independent SmileBASIC port on
-- the same system version byte for byte, so they are structural rather than
-- per-console. Still only *reported* unless a caller opts into asserting them.
M.EXACT = {
    cmd400  = 0x20,   -- 32 B, so 128 of them are exactly one 0x1000 page
    cmd1200 = 0xD0,   -- 208 B
}

-- Loose sanity windows for values that legitimately vary by title/edition.
M.RANGE = {
    cmd200  = {0x400, 0x20000},
    cmd2    = {0x400, 0x20000},
    domain  = {0x40, 0x10000},
    pin     = {0x400, 0x20000},
    storage = {0x400, 0x40000},
}

M.store = {}

function M.reset()
    M.store = {}
end

-- Returns ok, reason. Never raises: an implausible value is a finding, not a
-- crash. Callers decide whether it is fatal.
function M.plausible(key, value)
    if type(value) ~= "number" or value ~= math.floor(value) then
        return false, "not an integer"
    end
    local exact = M.EXACT[key]
    if exact then
        if value == exact then return true end
        return false, "expected exactly " .. exact
    end
    local window = M.RANGE[key]
    if not window then return true end
    if value < window[1] or value > window[2] then
        return false, str_format("outside %d..%d", window[1], window[2])
    end
    return true
end

-- Record one observation for `key`. Returns ok, reason.
function M.record(key, value, log_fn)
    if value == nil then return true end
    local list = M.store[key]
    if not list then list = {}; M.store[key] = list end
    list[#list + 1] = value
    local ok, reason = M.plausible(key, value)
    if not ok and log_fn then
        log_fn(str_format("AUTO: %s=%s implausible (%s)", key, tostring(value), reason))
    end
    return ok, reason
end

-- Record a division of a measured batch, e.g. 59 reservation objects. Returns
-- the per-object value, or nil when the batch does not divide evenly.
function M.record_batch(key, total, count, log_fn)
    if not total or not count or count <= 0 then return nil end
    if (total % count) ~= 0 then
        if log_fn then
            log_fn(str_format("AUTO: %s batch %d/%d does not divide evenly",
                key, total, count))
        end
        return nil
    end
    local each = total / count
    M.record(key, each, log_fn)
    return each
end

function M.cost(key)
    local list = M.store[key]
    if not list or #list == 0 then return nil end
    return list[#list]
end

function M.seen(key)
    local list = M.store[key]
    return list ~= nil and #list > 0
end

-- One-line audit for the run log. Values are reported, not asserted: they are
-- the per-console fingerprint we compare across runs and across editions.
function M.summary()
    local keys = {}
    for key in pairs(M.store) do keys[#keys + 1] = key end
    table.sort(keys)
    if #keys == 0 then return "AUTO: no observations" end
    local parts = {}
    for i = 1, #keys do
        local key = keys[i]
        parts[#parts + 1] = str_format("%s=%s", key, tostring(M.cost(key)))
    end
    return "AUTO: " .. tbl_concat(parts, " ")
end

-- True when the two structural constants were observed with the expected values.
-- Used by later stages to decide whether page-exact geometry can be trusted.
function M.structuralKnown()
    return M.cost("cmd400") == M.EXACT.cmd400 and
           M.cost("cmd1200") == M.EXACT.cmd1200
end

return M
