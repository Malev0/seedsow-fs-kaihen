-- s2_cacheplan.lua -- template retargeting + proof for the signed cache channel
--
-- The on-console encoder already exists (s2_fs.encode_signed_cache_offset) and
-- is byte-identical to the reference planner. What the reference has on top is
-- the pair that makes a *scan* affordable:
--
--   retarget(template, target)  recompute only the base word of a stored plan
--   valid(plan)                 prove the 0x28 bytes address the target
--
-- The reference measures its storage geometry once, then walks candidate bases
-- with retarget instead of re-running the 8-byte encoder search per candidate.
-- A scan of the 2-MiB grid with the encoder would be thousands of searches per
-- MiB; with retarget it is one 64-bit add per candidate.
--
-- All arithmetic here is byte-array arithmetic, because the values involved
-- (a full 64-bit offset and the wrapped base) are not representable exactly in
-- IEEE-754 doubles.

local P = require("s2_prim")
local FS = require("s2_fs")

local M = {}

local math_floor = math.floor
local str_format = string.format

M.BLOCK        = 0x4000
M.HEADER_BYTES = 0x28
M.RANGE        = { 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E }
M.WITHIN       = { 0, 0x40, 0x140, 0x200 }

local function forbidden(byte)
    return byte == 0 or byte == 0x2F or byte == 0x5C
end

-- 8-byte little-endian of a non-negative integer below 2^53.
local function u64_le(value)
    local out = {}
    local w = value
    for i = 1, 8 do
        local q = math_floor(w / 256)
        out[i] = w - q * 256
        w = q
    end
    return out
end

local function add_u64(a, b)
    local out = {}
    local carry = 0
    for i = 1, 8 do
        local sum = (a[i] or 0) + (b[i] or 0) + carry
        out[i] = sum % 256
        carry = math_floor(sum / 256)
    end
    return out, carry
end

-- 2^exponent modulo a small modulus, without leaving exact integer range.
local function pow2_mod(exponent, modulus)
    local value = 1
    local base = 2 % modulus
    while exponent > 0 do
        if exponent % 2 == 1 then value = (value * base) % modulus end
        base = (base * base) % modulus
        exponent = math_floor(exponent / 2)
    end
    return value
end

-- Whole 0x28 blob must be a clean UTF-8 string with no NUL, '/' or '\': the
-- bytes travel as a path. This is the check that rejects a retarget whose base
-- word cannot be written.
function M.utf8_clean(bytes)
    local state = { 0, 0, 0 }
    for i = 1, #bytes do
        local byte = bytes[i]
        if forbidden(byte) then return false, "forbidden byte at " .. i end
        state = P.utf8_step(state, byte)
        if not state then return false, "not utf8 at " .. i end
    end
    if state[1] ~= 0 then return false, "truncated utf8" end
    return true, ""
end

-- (offset >> 14) % bucketCount == 0, with offset negative.
--
-- U = unsigned offset, offset = U - 2^64, so the arithmetic shift is
-- (U >> 14) - 2^50. U >> 14 is computed from the byte array: the low 14 bits
-- come from bytes 1-2, and each higher byte contributes b[i] * 2^(8*(i-1)-14).
-- Its magnitude stays below 2^50, so it is exact in a double.
local function shift_divisible(offset_bytes, bucket_count)
    local head = math_floor((offset_bytes[1] + offset_bytes[2] * 256) / 16384)
    local sum = head
    local scale = 4
    for i = 3, 8 do
        sum = sum + offset_bytes[i] * scale
        scale = scale * 256
    end
    local shifted = sum - 1125899906842624   -- 2^50
    return (shifted % bucket_count) == 0
end

-- True when an 8-byte little-endian value is >= a small (< 2^40) threshold.
local function ge_small(bytes, value)
    for i = 8, 6, -1 do
        if bytes[i] ~= 0 then return true end
    end
    local low = 0
    for i = 5, 1, -1 do low = low * 256 + bytes[i] end
    return low >= value
end

-- Prove that a plan addresses its target. Returns ok, reason.
function M.valid(plan)
    if type(plan) ~= "table" or type(plan.bytes) ~= "table" then
        return false, "no plan"
    end
    local bytes = plan.bytes
    if #bytes ~= M.HEADER_BYTES then return false, "wrong length" end

    local ok, why = M.utf8_clean(bytes)
    if not ok then return false, why end

    local offset = {}
    for i = 1, 8 do offset[i] = bytes[i] end
    if offset[8] < 0x80 then return false, "offset not negative" end

    local read_offset = plan.readOffset
    local storage = plan.storageSize
    local cycle = plan.cycle
    if type(read_offset) ~= "number" or read_offset < 0 then
        return false, "bad readOffset"
    end
    if read_offset + M.BLOCK > (storage or 0) then return false, "read past storage" end
    if (cycle % M.BLOCK) ~= 0 then return false, "bad cycle" end

    local bucket_count = cycle / M.BLOCK
    if (math_floor(read_offset / M.BLOCK) % bucket_count) ~= 0 then
        return false, "readOffset not on a bucket"
    end
    if not shift_divisible(offset, bucket_count) then
        return false, "offset not bucket-aligned"
    end

    -- offset + RANGE must land in [readOffset + BLOCK, 2^63).
    -- offset is U - 2^64, so the true sum is positive exactly when U + RANGE
    -- carries out of bit 63-64; the wrapped bytes then hold the value.
    local sum, carry = add_u64(offset, M.RANGE)
    if carry == 0 then return false, "range sum negative" end
    if sum[8] >= 0x80 then return false, "range sum above 2^63" end
    if not ge_small(sum, read_offset + M.BLOCK) then
        return false, "range below readOffset"
    end

    -- The base word is offset + (target - readOffset) modulo 2^64, which is how
    -- the builder and retarget both construct it.
    local expected = add_u64(offset, u64_le(plan.target - read_offset))
    for i = 1, 8 do
        if bytes[0x20 + i] ~= expected[i] then
            return false, "base does not address target"
        end
    end
    return true, ""
end

-- Rebuild a stored plan for a different target: only the base word changes,
-- because the offset word and the range word are target-independent.
function M.retarget(plan, target)
    if type(plan) ~= "table" or type(plan.bytes) ~= "table" then return nil, "no plan" end
    local offset = {}
    for i = 1, 8 do offset[i] = plan.bytes[i] end
    local bias = target - plan.readOffset
    local base = add_u64(offset, u64_le(bias))

    local bytes = {}
    for i = 1, M.HEADER_BYTES do bytes[i] = plan.bytes[i] end
    for i = 1, 8 do bytes[0x20 + i] = base[i] end

    local candidate = {
        target      = target,
        storageSize = plan.storageSize,
        cycle       = plan.cycle,
        readOffset  = plan.readOffset,
        addressBias = bias,
        bytes       = bytes,
        baseBytes   = base,
        offsetBytes = offset,
    }
    local ok, why = M.valid(candidate)
    if not ok then return nil, why end
    return candidate, ""
end

-- Build a plan for a target by searching the storage with the encoder, stopping
-- at the first encoding that passes the proof.
function M.build(target, storage_size, cycle, max_attempts)
    cycle = cycle or 0x28000
    if (cycle % M.BLOCK) ~= 0 then return nil, "bad cycle" end
    local bucket_count = cycle / M.BLOCK
    local attempts = 0
    local limit = max_attempts or 64
    local start = 0
    while start + M.BLOCK <= storage_size and attempts < limit do
        for index = 1, #M.WITHIN do
            local read_offset = start + M.WITHIN[index]
            if read_offset + M.BLOCK <= storage_size then
                attempts = attempts + 1
                local encoded = FS.encode_signed_cache_offset(target - read_offset, bucket_count)
                if encoded then
                    local bytes = {}
                    for i = 1, M.HEADER_BYTES do bytes[i] = 0x41 end
                    for i = 1, 8 do bytes[i] = encoded.bytes[i] end
                    for i = 9, 16 do bytes[i] = 0x7E end
                    for i = 17, 20 do bytes[i] = 1 end
                    for i = 1, 8 do bytes[0x20 + i] = encoded.base_bytes[i] end
                    local plan = {
                        target = target, storageSize = storage_size,
                        cycle = cycle, readOffset = read_offset,
                        addressBias = target - read_offset, bytes = bytes,
                        baseBytes = encoded.base_bytes,
                        offsetBytes = encoded.bytes, attempts = attempts,
                    }
                    local ok = M.valid(plan)
                    if ok then return plan, "" end
                end
            end
        end
        start = start + cycle
    end
    return nil, "no proven encoding within " .. tostring(limit) .. " attempts"
end

-- Greedy cover of a candidate grid: how many stored templates does it take to
-- reach every candidate, and how long does the sweep take. This is the number
-- that decides whether a scan is affordable on-console.
function M.cover(storage_size, cycle, first, last, step, max_templates, now)
    now = now or function() return 0 end
    step = step or 0x200000
    max_templates = max_templates or 64

    local candidates = {}
    for target = first, last, step do candidates[#candidates + 1] = target end
    local total = #candidates
    local uncovered = {}
    for index = 1, total do uncovered[index] = true end

    local t0 = now()
    local remaining = total
    local templates = 0
    local builds = 0
    while remaining > 0 and templates < max_templates do
        local seed = nil
        for index = 1, total do
            if uncovered[index] then seed = candidates[index] break end
        end
        if not seed then break end
        local plan = M.build(seed, storage_size, cycle)
        builds = builds + 1
        if not plan then break end
        templates = templates + 1
        for index = 1, total do
            if uncovered[index] then
                if M.retarget(plan, candidates[index]) then
                    uncovered[index] = false
                    remaining = remaining - 1
                end
            end
        end
    end
    return {
        candidates = total,
        remaining = remaining,
        templates = templates,
        builds = builds,
        ms = now() - t0,
    }
end

-- ---------------------------------------------------------------------------
-- Universal header table (port of ns2jb retained/universal-header-table.cjs)
-- ---------------------------------------------------------------------------
--
-- The table is a greedy cover of the 2-MiB heap grid at the known FS heap
-- residues (0xd9000 and 0xdb000). Each record stores the target-independent
-- part of a proven plan (readOffset + the 0x20-byte offset/range/within
-- prefix); retargeting only rewrites the base word, so a scan can test every
-- candidate with one 64-bit add instead of re-running the encoder search.

M.TEMPLATE_BYTES = 0x30
M.HEAP_RESIDUES  = { 0xd9000, 0xdb000 }

function M.generate_universal(storage_size, cycle, residues, max_templates, now)
    residues = residues or M.HEAP_RESIDUES
    max_templates = max_templates or 64
    now = now or function() return 0 end
    local t0 = now()
    local records = {}
    local step = 0x200000
    for _, residue in ipairs(residues) do
        local candidates = {}
        for target = residue, storage_size - M.BLOCK, step do
            candidates[#candidates + 1] = target
        end
        local uncovered = {}
        for i = 1, #candidates do uncovered[i] = true end
        local remaining = #candidates
        while remaining > 0 and #records < max_templates do
            local seed = nil
            for i = 1, #candidates do
                if uncovered[i] then seed = candidates[i] break end
            end
            if not seed then break end
            local plan = M.build(seed, storage_size, cycle)
            if not plan then break end
            records[#records + 1] = {
                readOffset  = plan.readOffset,
                offsetBytes = plan.offsetBytes,
                bytes       = plan.bytes,
                storageSize = storage_size,
                cycle       = cycle,
                seed        = seed,
            }
            for i = 1, #candidates do
                if uncovered[i] and M.retarget(plan, candidates[i]) then
                    uncovered[i] = false
                    remaining = remaining - 1
                end
            end
        end
    end
    return {records = records, ms = now() - t0}
end

-- Rebuild a stored template record for a different target.
function M.retarget_record(record, target)
    if type(record) ~= "table" or type(record.bytes) ~= "table" then
        return nil, "no record"
    end
    return M.retarget({
        bytes       = record.bytes,
        readOffset  = record.readOffset,
        storageSize = record.storageSize,
        cycle       = record.cycle,
    }, target)
end

-- Report lines for the on-console probe: build, prove, retarget, prove again,
-- then a grid measurement.
function M.self_test(target, storage_size, cycle, retarget_offsets, now, grid_count)
    target = target or 0x2000000000
    storage_size = storage_size or 0x40000000
    cycle = cycle or 0x28000
    now = now or function() return 0 end
    local lines = {}

    local t0 = now()
    local plan, err = M.build(target, storage_size, cycle)
    local build_ms = now() - t0

    if not plan then
        lines[#lines + 1] = str_format("CACHEPLAN|build|FAIL|%s", tostring(err))
        return lines
    end
    lines[#lines + 1] = str_format(
        "CACHEPLAN|build|target=%s|readOffset=%s|attempts=%d|ms=%.1f",
        P.hex64(target), P.hex64(plan.readOffset), plan.attempts or 0, build_ms)
    local ok, why = M.valid(plan)
    lines[#lines + 1] = str_format("CACHEPLAN|valid|%s|%s", tostring(ok), tostring(why or ""))

    local offsets = retarget_offsets or { 0x1000, 0x200000, 0x2000000 }
    local good, bad = 0, 0
    for index = 1, #offsets do
        local moved, reason = M.retarget(plan, target + offsets[index])
        if moved then
            good = good + 1
            local ok2 = M.valid(moved)
            if not ok2 then
                lines[#lines + 1] = str_format(
                    "CACHEPLAN|retarget|%s|INVALID", P.hex64(target + offsets[index]))
            end
        else
            bad = bad + 1
            lines[#lines + 1] = str_format(
                "CACHEPLAN|retarget|%s|rejected|%s", P.hex64(target + offsets[index]),
                tostring(reason))
        end
    end
    lines[#lines + 1] = str_format("CACHEPLAN|retarget|ok=%d|rejected=%d", good, bad)

    -- Real scan geometry: candidates on the 2-MiB grid at our allocator's
    -- residue (0xd9000), not at the round seed.
    local grid_seed = target - (target % 0x200000) + 0xd9000
    local cover = M.cover(storage_size, cycle, grid_seed,
                          grid_seed + (grid_count or 64) * 0x200000, 0x200000, 32, now)
    lines[#lines + 1] = str_format(
        "CACHEPLAN|cover|candidates=%d|templates=%d|left=%d|ms=%.1f",
        cover.candidates, cover.templates, cover.remaining, cover.ms)
    return lines
end

return M
