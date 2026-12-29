-- s2_calib.lua — on-console calibration for the Seedsow fsp-srv heap groomer
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- Everything the deterministic groomer needs is an *allocator delta*, not an
-- absolute address: how many bytes does one command-200 storage cost, does a
-- command-400 object cost 0x20, is a 128-object group exactly one 0x1000 page.
-- Those deltas are stable across consoles and boots even though the FS heap base
-- is not, so they are the right constants to measure and the right values to
-- assert against later.
--
-- Nothing here touches the exploit: no scratch files outlive a section, no
-- cache state is installed, and the only handle left open is the borrowed root
-- session owned by the caller.

local P = require("s2_prim")
local MEAS = require("s2_meas")

local M = {}

local str_format = string.format
local math_min   = math.min

local SECTIONS = {
    "baseline", "counters", "mounts", "cmds", "storage", "fileops", "commit", "sdk",
    "gadgets",
}

M.SECTIONS = SECTIONS
-- Bumped whenever the calibration output changes shape; the /eval harness prints
-- this so a stale save:/s2_calib.lua is obvious instead of silently wrong.
M.VERSION = "0.4"

local function hex(v)
    if v == nil then return "nil" end
    return str_format("0x%x", P.u32_norm(v))
end

-- ---------------------------------------------------------------------------
-- Section: entry baseline
-- ---------------------------------------------------------------------------

local function section_baseline(m, out)
    local st = MEAS.settle(m, {pollLimit = 40, pollDelayMs = 20})
    out[#out + 1] = str_format("ENTRY|stable=%s|free=%s|min=%s|max=%s|polls=%d",
        tostring(st.stable), tostring(st.free), tostring(st.min),
        tostring(st.max), st.polls or 0)
    if st.error then out[#out + 1] = "ENTRY|error=" .. tostring(st.error) end
    local raw = {}
    for i = 1, math_min(#(st.samples or {}), 12) do
        raw[#raw + 1] = tostring(st.samples[i])
    end
    out[#out + 1] = "ENTRY|samples=" .. table.concat(raw, ",")
    return st
end

-- ---------------------------------------------------------------------------
-- Section: which of the 16 words move, and by how much
-- ---------------------------------------------------------------------------

local function section_counters(m, rt, fs, out)
    -- Settle first so the following read covers a nearly empty interval: a single
    -- command-1009 read reports the interval since the previous report, so without
    -- this the "before" numbers are stale launcher activity.
    local st = MEAS.settle(m, {pollLimit = 16})
    out[#out + 1] = "COUNTERS|settled=" .. tostring(st.stable) ..
        "|free=" .. tostring(st.free)
    local before = MEAS.read(m)
    if not before then out[#out + 1] = "COUNTERS|read-failed" return end
    MEAS.clear(m)
    local bufs = {}
    for i = 1, 8 do
        local h = fs.open_content_storage(m.root)
        if h == 0 then break end
        bufs[#bufs + 1] = h
    end
    local after = MEAS.read(m)
    local opened = #bufs
    for _, h in ipairs(bufs) do rt.close_handle(h) end
    MEAS.settle(m, {pollLimit = 12})
    if not after then out[#out + 1] = "COUNTERS|second-read-failed"; return end
    out[#out + 1] = str_format("COUNTERS|opened=%d|expectedBytes=%d",
        opened, opened * 7440)
    for i = 1, 16 do
        out[#out + 1] = str_format("COUNTERS|w%d|before=%s|after=%s|diff=%s",
            i, tostring(before[i]), tostring(after[i]),
            tostring(before[i] - after[i]))
    end
end

-- ---------------------------------------------------------------------------
-- Section: mounts visible from this process
-- ---------------------------------------------------------------------------

local function section_mounts(m, rt, out)
    local mounts = rt.list_mounts()
    out[#out + 1] = "MOUNTS|count=" .. tostring(#mounts)
    for _, entry in ipairs(mounts) do
        out[#out + 1] = str_format("MOUNTS|name=%s|objId=%s|handle=%s",
            tostring(entry.name), tostring(entry.objId),
            tostring(entry.handle))
    end
end

-- ---------------------------------------------------------------------------
-- Section: per-command allocation cost
-- ---------------------------------------------------------------------------

local function probe_command(m, rt, fs, dom, cmd, count, out)
    local opened, bad = {}, nil
    local pkt = P.domain_packet(dom.rootObj, cmd, "")
    local label = str_format("cmd%dx%d", cmd, count)
    -- Domain replies carry a 32-byte domain header plus the object list, so they
    -- must be parsed with {domain = true}. Getting this wrong yields no `objects`
    -- field at all, which is what the first calibration run hit.
    local opts = {domain = true, data_size = 0}
    local row = MEAS.delta(m, "open:" .. label, function()
        for i = 1, count do
            local rep = fs.send_packet(dom.handle, pkt, nil, opts)
            if rep.transport ~= 0 then
                error("transport " .. hex(rep.transport) .. " at " .. i)
            end
            if rep.result ~= 0 then
                error("result " .. hex(rep.result) .. " at " .. i)
            end
            local objects = rep.objects
            if type(objects) ~= "table" or #objects ~= 1 then
                error("objects=" .. tostring(objects and #objects) .. " at " .. i)
            end
            local id = objects[1]
            if type(id) ~= "number" or id <= 0 or id > 0xFFFF then
                error("implausible object id " .. tostring(id) .. " at " .. i)
            end
            opened[#opened + 1] = id
        end
    end, {pollLimit = 24})
    out[#out + 1] = str_format(
        "CMD|%d|n=%d|ok=%s|peak=%s|net=%s|perNet=%s|perPeak=%s%s",
        cmd, count, tostring(row.ok), tostring(row.peakDrop),
        tostring(row.netDrop),
        (row.netDrop and str_format("%.2f", row.netDrop / count)) or "nil",
        (row.peakDrop and str_format("%.2f", row.peakDrop / count)) or "nil",
        row.error and ("|err=" .. row.error) or "")
    if #opened ~= count then
        out[#out + 1] = str_format("CMD|%d|n=%d|opened=%d", cmd, count, #opened)
    end
    if #opened > 0 then
        MEAS.delta(m, "close:" .. label, function()
            for i = #opened, 1, -1 do
                fs.send_packet(dom.handle, P.domain_close_object(opened[i]), nil, opts)
            end
        end, {pollLimit = 24})
    end
end

local function section_cmds(m, rt, fs, out)
    local dom = nil
    local row = MEAS.delta(m, "domain:open", function()
        dom = fs.open_domain_session()
        if not dom then error("open_domain_session failed") end
    end, {pollLimit = 16})
    out[#out + 1] = str_format("DOMAIN|open|ok=%s|net=%s|root=%s",
        tostring(row.ok and dom ~= nil), tostring(row.netDrop),
        dom and tostring(dom.rootObj) or "nil")
    if not dom then return end
    -- 200 = content storage, 2 = filesystem, 1200 = the 0xd0-byte object Seedsow
    -- already uses, 400 = the 0x20-byte object the reference engine uses as its
    -- page-granular filler (128 x 0x20 == one 0x1000 page).
    for _, cmd in ipairs({200, 2, 1200, 400}) do
        probe_command(m, rt, fs, dom, cmd, 4, out)
    end
    probe_command(m, rt, fs, dom, 400, 128, out)
    probe_command(m, rt, fs, dom, 400, 256, out)
    local closed = MEAS.delta(m, "domain:close", function()
        rt.close_handle(dom.handle)
    end, {pollLimit = 16})
    out[#out + 1] = str_format("DOMAIN|close|net=%s|free=%s",
        tostring(closed.netDrop), tostring(closed.after))
end

-- ---------------------------------------------------------------------------
-- Section: storage read cost
-- ---------------------------------------------------------------------------

local function section_storage(m, rt, fs, out)
    local storage = fs.open_content_storage(m.root)
    if storage == 0 then out[#out + 1] = "STORAGE|open-failed"; return end
    local sz = fs.ipc_storage_get_size(storage)
    out[#out + 1] = str_format("STORAGE|size=%s|error=%s",
        tostring(sz.size), tostring(sz.error))
    local small = rt.alloc_page(0x3000, false)
    local large = rt.alloc_page(0x101000, false)
    MEAS.delta(m, "storage:read:0x1000", function()
        local r = fs.ipc_storage_read(storage, 0, 0x1000, small)
        if r.error ~= 0 then error("read " .. hex(r.error)) end
    end, {pollLimit = 16})
    MEAS.delta(m, "storage:read:0x100000", function()
        local r = fs.ipc_storage_read(storage, 0, 0x100000, large)
        if r.error ~= 0 then error("read " .. hex(r.error)) end
    end, {pollLimit = 16})
    rt.free_raw(small)
    rt.free_raw(large)
    rt.close_handle(storage)
end

-- ---------------------------------------------------------------------------
-- Section: filesystem operation costs on save:
-- ---------------------------------------------------------------------------

local function section_fileops(m, rt, fs, out)
    local mount = fs.open_mount("save")
    if not mount then out[#out + 1] = "FILEOPS|save-mount-unavailable"; return end
    local h = mount.handle
    local dir = "/s2cal"
    local path = dir .. "/probe.bin"
    local SIZE = 0x1000
    local buf = rt.alloc_page(0x3000, false)

    fs.ipc_delete_directory_recursively(h, dir)
    MEAS.delta(m, "fs:mkdir", function()
        local rc = fs.ipc_create_directory(h, dir)
        if rc ~= 0 then error("mkdir " .. hex(rc)) end
    end, {pollLimit = 16})
    MEAS.delta(m, "fs:create", function()
        local rc = fs.ipc_create_file(h, path, SIZE)
        if rc ~= 0 then error("create " .. hex(rc)) end
    end, {pollLimit = 16})
    MEAS.delta(m, "fs:write:0x1000", function()
        local fh = fs.ipc_open_file(h, path, 3)
        if fh == 0 then error("open failed") end
        rt.memset(buf, 0x66, SIZE)
        local pkt = P.packet(1, P.u64s(0) .. P.u64s(0) .. P.u64s(SIZE),
            {a = {{addr = buf, size = SIZE, mode = 1}}})
        local rep = fs.send_packet(fh, pkt)
        rt.close_handle(fh)
        if rep.transport ~= 0 or rep.result ~= 0 then
            error("write " .. hex(rep.result))
        end
    end, {pollLimit = 16})
    MEAS.delta(m, "fs:commit", function()
        local rc = fs.ipc_commit(h)
        if rc ~= 0 then error("commit " .. hex(rc)) end
    end, {pollLimit = 24})
    fs.ipc_delete_directory_recursively(h, dir)
    fs.ipc_commit(h)
    rt.free_raw(buf)
    rt.close_handle(h)
end

-- ---------------------------------------------------------------------------
-- Section: commit-data touch strategy
-- ---------------------------------------------------------------------------
--
-- Seedsow currently dirties the save with one contiguous 7 MiB File.Write. The
-- reference engine instead writes one byte into each of 64 distinct 16 KiB save
-- blocks, which keeps the save-wide commit mutex held without paying for a large
-- contiguous allocation inside FS. Measure both so the swap can be decided from
-- data.

local function touch_write(rt, fs, fh, buf, size, blocks, stride)
    for i = 0, blocks - 1 do
        local off = i * stride
        if off + 1 > size then break end
        local pkt = P.packet(1, P.u64s(0) .. P.u64s(off) .. P.u64s(1),
            {a = {{addr = buf, size = 1, mode = 1}}})
        local rep = fs.send_packet(fh, pkt)
        if rep.transport ~= 0 or rep.result ~= 0 then
            error("touch " .. hex(rep.result) .. " at " .. off)
        end
    end
end

local function section_commit(m, rt, fs, out)
    local mount = fs.open_mount("save")
    if not mount then out[#out + 1] = "COMMIT|save-mount-unavailable"; return end
    local h = mount.handle
    local dir = "/s2cal"
    local path = dir .. "/commit_data"
    local BLOCKS, STRIDE = 64, 0x4000
    local SIZE = BLOCKS * STRIDE
    local buf = rt.alloc_page(0x101000, false)
    fs.ipc_delete_directory_recursively(h, dir)
    fs.ipc_create_directory(h, dir)
    fs.ipc_commit(h)
    if fs.ipc_create_file(h, path, SIZE) ~= 0 then
        out[#out + 1] = "COMMIT|create-failed"
        rt.free_raw(buf)
        rt.close_handle(h)
        return
    end

    rt.memset(buf, 0x66, SIZE)
    local large = MEAS.delta(m, "commit:single-0x100000", function()
        local fh = fs.ipc_open_file(h, path, 3)
        if fh == 0 then error("open failed") end
        local pkt = P.packet(1, P.u64s(0) .. P.u64s(0) .. P.u64s(SIZE),
            {a = {{addr = buf, size = SIZE, mode = 1}}})
        local rep = fs.send_packet(fh, pkt)
        rt.close_handle(fh)
        if rep.transport ~= 0 or rep.result ~= 0 then
            error("write " .. hex(rep.result))
        end
    end, {pollLimit = 32})
    out[#out + 1] = str_format("COMMIT|single|ok=%s|peak=%s|net=%s",
        tostring(large.ok), tostring(large.peakDrop), tostring(large.netDrop))

    local start = rt.now_ms()
    local touched = MEAS.delta(m, "commit:touch64", function()
        local fh = fs.ipc_open_file(h, path, 7)
        if fh == 0 then error("open failed") end
        touch_write(rt, fs, fh, buf, SIZE, BLOCKS, STRIDE)
        rt.close_handle(fh)
    end, {pollLimit = 32})
    local elapsed = rt.now_ms() - start
    out[#out + 1] = str_format("COMMIT|touch|ok=%s|peak=%s|net=%s|ms=%d",
        tostring(touched.ok), tostring(touched.peakDrop),
        tostring(touched.netDrop), elapsed or 0)

    fs.ipc_file_invalidate(h, path, SIZE)
    fs.ipc_delete_directory_recursively(h, dir)
    fs.ipc_commit(h)
    rt.free_raw(buf)
    rt.close_handle(h)
end

-- ---------------------------------------------------------------------------
-- Section: SDK gadget scan
-- ---------------------------------------------------------------------------

local function section_sdk(m, rt, out)
    local ok, scan = pcall(MEAS.scan_sdk, m, nil, {hitLimit = 6})
    if not ok then
        out[#out + 1] = "SDK|scan-error|" .. tostring(scan)
        return
    end
    out[#out + 1] = str_format("SDK|base=%s|maps=%d",
        hex(rt.SDK), #(scan.extents or {}))
    local readableBytes, codeBytes, readable = 0, 0, 0
    for i, ext in ipairs(scan.extents or {}) do
        local isReadable = ((ext.perm or 0) % 2) == 1
        if isReadable then
            readable = readable + 1
            readableBytes = readableBytes + ext.size
            if (ext.perm or 0) % 8 >= 4 then codeBytes = codeBytes + ext.size end
        end
        out[#out + 1] = str_format("SDK|map%d|base=%s|size=%s|type=%d|perm=%d",
            i, hex(ext.base), hex(ext.size), ext.mem_type or -1, ext.perm or -1)
    end
    out[#out + 1] = str_format("SDK|readableMaps=%d|readableBytes=%s|codeBytes=%s",
        readable, tostring(readableBytes), tostring(codeBytes))
    for _, name in ipairs(scan.order or {}) do
        local g = scan.gadgets[name]
        local hitList = {}
        for i, hit in ipairs(g.hits) do
            hitList[#hitList + 1] = str_format("%s%s", hex(hit.offset),
                hit.entry and "*" or "")
            if i >= 6 then break end
        end
        out[#out + 1] = str_format("SDK|%s|entry=%d|hits=%d|scanned=%s|at=%s",
            name, g.entryHits, #g.hits, tostring(g.scanned),
            table.concat(hitList, ","))
    end
end

-- ---------------------------------------------------------------------------
-- Section: SDK leaf-gadget self-test (RISKY: calls scanned functions)
-- ---------------------------------------------------------------------------
--
-- Every candidate is a three-instruction leaf located at a function entry, but a
-- mis-identified leaf would execute arbitrary SDK code and can fault the game.
-- Only run this once the read-only `sdk` section looks sane. Values are chosen to
-- stay below 2^53 so the Lua 5.1 double results compare exactly.

local GADGET_ORDER = {
    "equal64", "load64", "store32", "store64", "load32", "memEqualValue64",
    "memoryEqual64", "and32", "memoryZero32", "memoryNonzero32",
    "memoryZero64", "memoryNonzero64",
}

local function section_gadgets(m, rt, out)
    local ok, scan = pcall(MEAS.scan_sdk, m, nil, {hitLimit = 8})
    if not ok then
        out[#out + 1] = "GADGET|scan-error|" .. tostring(scan)
        return
    end
    local pick = {}
    for _, name in ipairs(GADGET_ORDER) do
        local g = scan.gadgets[name]
        local off = nil
        if g then
            for _, hit in ipairs(g.hits) do
                if hit.entry then off = hit.offset break end
            end
        end
        pick[name] = off
        out[#out + 1] = str_format("GADGET|pick|%s=%s",
            name, off and hex(off) or "none")
    end

    local buf = rt.alloc_page(0x1000, false)
    rt.memset(buf, 0, 0x400)
    local const = P.unhex("6655443322110000")   -- 0x00112233445566 LE
    rt.wr(buf + 0x100, const)
    local want = P.u64(const, 0)
    local function call(name, a, b, c, d)
        local off = pick[name]
        if not off then return nil, "no-candidate" end
        local okc, v = pcall(rt.N.call_deep, rt.SDK + off, a or 0, b or 0, c or 0, d or 0, 0)
        if not okc then return nil, tostring(v) end
        return v
    end
    local function report(name, expect, got, err)
        out[#out + 1] = str_format("GADGET|%s|expect=%s|got=%s%s",
            name, tostring(expect), tostring(got),
            err and ("|err=" .. err) or "")
    end

    local v, e = call("equal64", want, want)
    report("equal64.same", 1, v, e)
    v, e = call("equal64", want, want + 1)
    report("equal64.diff", 0, v, e)
    v, e = call("load64", buf + 0x100)
    report("load64", want, v, e)
    v, e = call("load32", buf + 0x100)
    report("load32", 0x33445566, v, e)
    v, e = call("store32", buf + 0x108, 0x0BADC0DE)
    report("store32.call", nil, v, e)
    out[#out + 1] = str_format("GADGET|store32.readback|expect=%s|got=%s",
        hex(0x0BADC0DE), hex(P.u32(rt.rd(buf + 0x108, 4), 0)))
    v, e = call("store64", buf + 0x110, want + 0x10)
    report("store64.call", nil, v, e)
    out[#out + 1] = str_format("GADGET|store64.readback|expect=%s|got=%s",
        hex(want + 0x10), hex(P.u64(rt.rd(buf + 0x110, 8), 0)))
    v, e = call("memEqualValue64", buf + 0x100, want)
    report("memEq.same", 1, v, e)
    v, e = call("memEqualValue64", buf + 0x100, want + 2)
    report("memEq.diff", 0, v, e)
    rt.wr(buf + 0x120, P.u64s(want))
    v, e = call("memoryEqual64", buf + 0x100, buf + 0x120)
    report("memEqual64.same", 1, v, e)
    rt.wr(buf + 0x120, P.u64s(want + 1))
    v, e = call("memoryEqual64", buf + 0x100, buf + 0x120)
    report("memEqual64.diff", 0, v, e)
    v, e = call("and32", 0xF0F0, 0x0FF0)
    report("and32", 0x00F0, v, e)
    rt.wr(buf + 0x130, P.u32s(0))
    v, e = call("memoryZero32", buf + 0x130)
    report("memZero32.zero", 1, v, e)
    rt.wr(buf + 0x130, P.u32s(1))
    v, e = call("memoryZero32", buf + 0x130)
    report("memZero32.nonzero", 0, v, e)
    v, e = call("memoryNonzero32", buf + 0x130)
    report("memNonzero32.nonzero", 1, v, e)
    rt.wr(buf + 0x130, P.u32s(0))
    v, e = call("memoryNonzero32", buf + 0x130)
    report("memNonzero32.zero", 0, v, e)
    rt.wr(buf + 0x138, P.u64s(0))
    v, e = call("memoryZero64", buf + 0x138)
    report("memZero64.zero", 1, v, e)
    rt.wr(buf + 0x138, P.u64s(1))
    v, e = call("memoryZero64", buf + 0x138)
    report("memZero64.nonzero", 0, v, e)
    v, e = call("memoryNonzero64", buf + 0x138)
    report("memNonzero64.nonzero", 1, v, e)
    rt.wr(buf + 0x138, P.u64s(0))
    v, e = call("memoryNonzero64", buf + 0x138)
    report("memNonzero64.zero", 0, v, e)

    MEAS.note(m, "gadgets", "self-test complete")
    rt.free_raw(buf)
end

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

local function call_section(name, m, rt, fs, out)
    if name == "mounts" then
        section_mounts(m, rt, out)
    elseif name == "sdk" then
        section_sdk(m, rt, out)
    elseif name == "baseline" then
        section_baseline(m, out)
    elseif name == "counters" then
        section_counters(m, rt, fs, out)
    elseif name == "cmds" then
        section_cmds(m, rt, fs, out)
    elseif name == "storage" then
        section_storage(m, rt, fs, out)
    elseif name == "fileops" then
        section_fileops(m, rt, fs, out)
    elseif name == "commit" then
        section_commit(m, rt, fs, out)
    elseif name == "gadgets" then
        section_gadgets(m, rt, out)
    else
        return false
    end
    return true
end

-- opts.only  : name or list of names; default = baseline + mounts + cmds + sdk
-- opts.root  : borrowed fsp-srv session
-- opts.limit : cap on returned lines
function M.run(rt, fs, opts)
    opts = opts or {}
    local wanted = opts.only
    if type(wanted) == "string" then wanted = {wanted} end
    if not wanted then
        wanted = {"baseline", "mounts", "cmds", "sdk"}
    end

    local out = {}
    local m = MEAS.new(rt, fs, {root = opts.root})
    local ok, err = pcall(function()
        for i = 1, #wanted do
            local name = wanted[i]
            if not call_section(name, m, rt, fs, out) then
                out[#out + 1] = "CALIB|unknown-section|" .. tostring(name)
            end
        end
    end)
    if not ok then out[#out + 1] = "CALIB|error|" .. tostring(err) end
    MEAS.release(m)

    -- Fold the measurement journal in so a section's own deltas are visible even
    -- when the caller only asked for one part.
    if opts.journal ~= false then
        local lines = MEAS.lines(m)
        for i = 1, #lines do out[#out + 1] = lines[i] end
    end
    local cap = opts.limit or 400
    if #out > cap then
        local trimmed = {}
        for i = 1, cap do trimmed[i] = out[i] end
        return trimmed
    end
    return out
end

-- Convenience for an /eval harness: run everything and return one string.
function M.run_text(rt, fs, opts)
    local lines = M.run(rt, fs, opts)
    return table.concat(lines, "\n")
end

return M
