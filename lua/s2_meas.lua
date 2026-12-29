-- s2_meas.lua — FS StandardAllocator accounting, settle polling, calibration & SDK scan
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- fsp-srv command 1009 returns a 16 x u64 memory report. Word 6 (1-based) is the
-- free-byte count of FS's StandardAllocator. Two properties matter:
--
--   1. It is a *low-water* value accumulated since the previous report. Reading
--      it consumes the interval, so one read after an operation reports the
--      deepest allocation that operation caused, while two back-to-back reads
--      report a near-empty interval.
--   2. Consequently "quiescent" must be established by repeated clear+read
--      pairs that agree, never by a single sample.
--
-- This module owns that discipline so the exploit can assert exact allocator
-- deltas instead of tolerating jitter.

local P = require("s2_prim")

local M = {}

local math_min   = math.min
local str_format = string.format

-- 1-based index of the free-byte word inside the command-1009 report.
M.FREE_WORD    = 6
M.REPORT_WORDS = 16
M.REPORT_BYTES = 128

M.DEFAULTS = {
    pollLimit     = 64,   -- samples before declaring "not settled"
    pollDelayMs   = 20,   -- spacing between samples
    stableSamples = 2,    -- consecutive equal samples required for quiescence
}

-- ---------------------------------------------------------------------------
-- 1. Construction
-- ---------------------------------------------------------------------------

-- opts.root: reuse an open fsp-srv session (SetCurrentProcess already done).
--            The session is borrowed, never closed here.
function M.new(rt, fs, opts)
    opts = opts or {}
    local m = {
        rt      = rt,
        fs      = fs,
        journal = {},
        notes   = {},
        opts    = opts,
    }
    m.pkt, m.pkt_raw = rt.alloc_page(0x2000, false)
    if opts.root then
        m.root = opts.root
        m.owns_root = false
    else
        m.root = fs.open_fsp_session()
        m.owns_root = true
    end
    if m.root == 0 then error("s2_meas: fsp-srv session unavailable") end
    return m
end

-- ---------------------------------------------------------------------------
-- 2. Raw command-1009 sampling
-- ---------------------------------------------------------------------------

local function counters_of(m, rep)
    local raw = m.rt.rd(m.pkt + rep.data_offset, M.REPORT_BYTES)
    local out = {}
    for i = 1, M.REPORT_WORDS do
        out[i] = P.u64(raw, (i - 1) * 8)
    end
    return out
end

-- One consume-and-report. Returns the 16-word counter table, or nil plus the
-- transport/result code that failed.
function M.read(m)
    local rep = m.fs.send_packet(m.root, P.packet(1009, ""), m.pkt)
    if rep.transport ~= 0 then return nil, rep.transport end
    if rep.result ~= 0 then return nil, rep.result end
    return counters_of(m, rep)
end

-- Free bytes from one report (consumes the interval).
function M.free(m)
    local c, err = M.read(m)
    if not c then return nil, err end
    return c[M.FREE_WORD]
end

-- Discard whatever low-water mark has accumulated so the next read attributes
-- only the work performed in between.
function M.clear(m)
    local rep = m.fs.send_packet(m.root, P.packet(1009, ""), m.pkt)
    return rep.transport == 0 and rep.result == 0
end

-- Poll clear+read until `stableSamples` consecutive readings agree.
-- Returns {stable, free, polls, samples, min, max}.
function M.settle(m, o)
    o = o or {}
    local limit = o.pollLimit or M.DEFAULTS.pollLimit
    local delay = o.pollDelayMs or M.DEFAULTS.pollDelayMs
    local need  = o.stableSamples or M.DEFAULTS.stableSamples
    local samples, same, last = {}, 0, nil
    local lo, hi = nil, nil
    for i = 1, limit do
        if i > 1 and delay > 0 then m.rt.wait_ms(delay) end
        local c, err = M.read(m)
        if not c then
            return {stable = false, error = err, samples = samples,
                    polls = i, min = lo, max = hi}
        end
        local v = c[M.FREE_WORD]
        samples[i] = v
        lo = (lo == nil or v < lo) and v or lo
        hi = (hi == nil or v > hi) and v or hi
        if v == last then same = same + 1 else same = 1; last = v end
        if same >= need then
            return {stable = true, free = v, polls = i, samples = samples,
                    min = lo, max = hi}
        end
    end
    return {stable = false, free = last, polls = limit, samples = samples,
            min = lo, max = hi}
end

-- Settle, but only accept a reading that is one of `values`. A stray sample
-- outside the set resets the agreement counter, so the accepted value is always
-- a *stable* member of the set.
function M.settle_any(m, values, o)
    o = o or {}
    local limit = o.pollLimit or M.DEFAULTS.pollLimit
    local delay = o.pollDelayMs or M.DEFAULTS.pollDelayMs
    local allowed, order = {}, {}
    for i = 1, #values do
        allowed[values[i]] = true
        order[#order + 1] = values[i]
    end
    local samples, same, last = {}, 0, nil
    for i = 1, limit do
        if i > 1 and delay > 0 then m.rt.wait_ms(delay) end
        local c, err = M.read(m)
        if not c then
            return {stable = false, matched = false, error = err,
                    samples = samples, polls = i, accepted = order}
        end
        local v = c[M.FREE_WORD]
        samples[i] = v
        if allowed[v] and v == last then
            same = same + 1
        else
            same = allowed[v] and 1 or 0
        end
        last = v
        if same >= (o.stableSamples or M.DEFAULTS.stableSamples) then
            return {stable = true, matched = true, free = v, polls = i,
                    samples = samples, accepted = order}
        end
    end
    return {stable = false, matched = false, free = last, polls = limit,
            samples = samples, accepted = order}
end

-- ---------------------------------------------------------------------------
-- 3. Attributed measurements
-- ---------------------------------------------------------------------------

local function push(m, row)
    row.seq = #m.journal + 1
    m.journal[#m.journal + 1] = row
    return row
end

function M.note(m, label, value)
    return push(m, {label = label, kind = "note", value = value})
end

-- Run `fn` and attribute the allocator traffic it caused.
--   before   : settled standing free bytes
--   peak     : low-water observed across `fn` (deepest allocation)
--   after    : settled standing free bytes afterwards
--   peakDrop : before - peak     (how much was consumed at the worst moment)
--   netDrop  : before - after    (what stayed allocated)
function M.delta(m, label, fn, o)
    o = o or {}
    local before = M.settle(m, o)
    if before.stable then M.clear(m) end
    local ok, err = pcall(fn)
    local peak = M.free(m)
    local after = M.settle(m, o)
    local row = push(m, {
        label   = label,
        kind    = "delta",
        ok      = ok,
        error   = (not ok) and tostring(err) or nil,
        before  = before.free,
        peak    = peak,
        after   = after.free,
        settled = before.stable and after.stable,
    })
    if before.free and peak then row.peakDrop = before.free - peak end
    if before.free and after.free then row.netDrop = before.free - after.free end
    if o.expectPeak and row.peakDrop then
        row.peakOk = (row.peakDrop == o.expectPeak)
    end
    if o.expectNet and row.netDrop then
        row.netOk = (row.netDrop == o.expectNet)
    end
    return row
end

-- Settle and require the standing value to be exactly `expected`.
function M.expect_free(m, expected, o)
    local st = M.settle(m, o)
    st.expected = expected
    st.ok = st.stable and st.free == expected
    if st.free and expected then st.delta = st.free - expected end
    return st
end

-- ---------------------------------------------------------------------------
-- 4. Reporting
-- ---------------------------------------------------------------------------

function M.lines(m)
    local out = {}
    for i = 1, #m.journal do
        local r = m.journal[i]
        if r.kind == "note" then
            out[#out + 1] = str_format("MEAS|%d|note|%s|%s", r.seq, r.label,
                tostring(r.value))
        else
            out[#out + 1] = str_format(
                "MEAS|%d|delta|%s|ok=%s|before=%s|peak=%s|after=%s|peakDrop=%s|netDrop=%s%s%s%s",
                r.seq, r.label, tostring(r.ok),
                tostring(r.before), tostring(r.peak), tostring(r.after),
                tostring(r.peakDrop), tostring(r.netDrop),
                r.peakOk ~= nil and ("|peakOk=" .. tostring(r.peakOk)) or "",
                r.netOk ~= nil and ("|netOk=" .. tostring(r.netOk)) or "",
                r.error and ("|err=" .. r.error) or "")
        end
    end
    return out
end

function M.release(m)
    if m.pkt_raw and m.pkt_raw ~= 0 then
        m.rt.free_raw(m.pkt_raw)
        m.pkt_raw, m.pkt = 0, 0
    end
    if m.owns_root and m.root and m.root ~= 0 then
        m.rt.close_handle(m.root)
        m.root = 0
    end
end

-- ---------------------------------------------------------------------------
-- 5. SDK leaf-gadget discovery
-- ---------------------------------------------------------------------------
--
-- The 13-worker wave can only make a decision natively if the game's own nnSdk
-- exposes a leaf comparison. These three-instruction shapes are the ones the
-- reference engine uses, but their byte offsets differ per game build, so we
-- locate them by exact instruction signature and then require that the match is
-- a function entry (preceded by `ret`).
--
-- Scan-only: nothing here calls the candidates. Validation is a separate,
-- explicit step because a mis-identified leaf would fault inside a worker.

M.GADGET_PATTERNS = {
    -- cmp x0, x1 ; cset w0, eq ; ret    -> returns 1 when equal, 0 when different
    -- (measured on Seedsow's nnSdk at SDK+0xD7E80; the reference engine's leaf of
    -- the same shape has the opposite polarity, so never assume which one it is).
    equal64         = "1f0001ebe0179f1ac0035fd6",
    -- ldr x0, [x0] ; ret
    load64          = "000040f9c0035fd6",
    -- ldr w0, [x0] ; ret
    load32          = "000040b9c0035fd6",
    -- str x1, [x0] ; ret
    store64         = "010000f9c0035fd6",
    -- str w1, [x0] ; ret
    store32         = "010000b9c0035fd6",
    -- and w0, w0, w1 ; ret
    and32           = "0000010ac0035fd6",
    -- ldr x8,[x0] ; cmp x8,x1 ; cset w0,eq ; ret  (1 when equal)
    memEqualValue64 = "080040f91f0101ebe0179f1ac0035fd6",
    -- ldr x8,[x0] ; ldr x9,[x1] ; cmp x8,x9 ; cset w0,eq ; ret  (1 when equal)
    memoryEqual64   = "080040f9290040f91f0109ebe0179f1ac0035fd6",
    -- ldr w8,[x0] ; cmp w8,#0 ; cset w0,eq ; ret  (1 when zero)
    memoryZero32    = "080040b91f010071e0179f1ac0035fd6",
    -- ldr w8,[x0] ; cmp w8,#0 ; cset w0,ne ; ret  (1 when nonzero)
    memoryNonzero32 = "080040b91f010071e0079f1ac0035fd6",
    -- ldr x8,[x0] ; cmp x8,#0 ; cset w0,eq ; ret  (1 when zero)
    memoryZero64    = "080040f91f0100f1e0179f1ac0035fd6",
    -- ldr x8,[x0] ; cmp x8,#0 ; cset w0,ne ; ret  (1 when nonzero)
    memoryNonzero64 = "080040f91f0100f1e0079f1ac0035fd6",
}

local RET_INSN = P.unhex("c0035fd6")

-- Walk the module mappings that start at the SDK base and return their extents.
local function sdk_extents(rt, max_maps)
    local out = {}
    local cur = rt.SDK
    for _ = 1, max_maps or 16 do
        local q = rt.query_memory(cur)
        if not q or q.rc ~= 0 or not q.size or q.size <= 0 then break end
        if q.base ~= cur then break end
        out[#out + 1] = {base = q.base, size = q.size,
                         mem_type = q.mem_type, perm = q.perm}
        cur = q.base + q.size
    end
    return out
end

-- Scan readable mappings starting at the SDK base. Returns
--   {extents = ..., order = {...}, gadgets = {name = {hits, entryHits, scanned}}}
function M.scan_sdk(m, patterns, o)
    o = o or {}
    local rt = m.rt
    local limit = o.hitLimit or 8
    local chunk = o.chunk or 0x10000
    local overlap = o.overlap or 32
    local pats = patterns or M.GADGET_PATTERNS
    local extents = sdk_extents(rt, o.maxMaps)
    local gadgets, order = {}, {}

    for name, hex in pairs(pats) do
        gadgets[name] = {pattern = hex, needle = P.unhex(hex),
                         hits = {}, entryHits = 0, scanned = 0}
        order[#order + 1] = name
    end
    table.sort(order)

    for e = 1, #extents do
        local ext = extents[e]
        local readable = ((ext.perm or 0) % 2) == 1
        if readable and ext.size <= 0x2000000 then
            local off = 0
            while off < ext.size do
                local take = math_min(chunk, ext.size - off)
                local want = math_min(take + overlap, ext.size - off)
                local ok, bytes = pcall(rt.rd, ext.base + off, want)
                if not ok or type(bytes) ~= "string" or #bytes < take then break end
                for i = 1, #order do
                    local g = gadgets[order[i]]
                    g.scanned = g.scanned + take
                    local from = 1
                    while #g.hits < limit do
                        local at = bytes:find(g.needle, from, true)
                        if not at or at > take then break end
                        local addr = ext.base + off + at - 1
                        local entry = false
                        if addr - rt.SDK >= 4 then
                            local prev = rt.rd(addr - 4, 4)
                            entry = (prev == RET_INSN)
                        end
                        g.hits[#g.hits + 1] = {
                            offset  = addr - rt.SDK,
                            entry   = entry,
                            segment = e,
                        }
                        if entry then g.entryHits = g.entryHits + 1 end
                        from = at + 1
                    end
                end
                if want <= take then break end
                off = off + take
            end
        end
    end
    return {extents = extents, gadgets = gadgets, order = order}
end

return M
