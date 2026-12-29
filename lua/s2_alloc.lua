-- s2_alloc.lua — fsp-srv StandardAllocator class index & layout derivation
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- Ported from ns2jb's engine/switch2/memory/standard-allocator-state.cjs and
-- engine/switch2/retained/cache-discovery.cjs. The fsp-srv heap allocator
-- stores a 24-byte header at heapBase:
--   [0]  total pages (0x600 for the 6 MiB heap)
--   [8]  heapBase + PAGE_TO_SPAN_OFFSET (0xa40)
--   [16] heapBase + PAGE_CLASS_OFFSET (0xa40 + totalPages*8 = 0x3a40)
-- The page class table is one byte per page (0 = free, 1..57 = size class);
-- the page-to-span table is one u64 span pointer per page. Walking the class
-- table gives the class-51 (0x600) and class-55 spans directly, which is how
-- ns2jb finds the cache array and owner without a metadata window scan.
--
-- Verified against the Seedsow fsp-srv dump: the allocator initializer at
-- 0x292208570 computes span = heapBase + 0xa40 and class = span + pages*8,
-- and the first allocator's heap base 0x292ad9000 has residue 0xd9000
-- (variant-b) with 0x600 pages.

local P = require("s2_prim")

local M = {}

local str_format = string.format
local math_floor = math.floor

M.PAGE_SIZE           = 0x1000
M.TOTAL_PAGES         = 0x600
M.PAGE_TO_SPAN_OFFSET = 0xa40
M.PAGE_CLASS_OFFSET   = 0x3a40
M.INDEX_BYTES         = 0x5000
M.MAX_CLASS51         = 16
M.MAX_CLASS55         = 32

-- Known fsp-srv heap layouts (ns2jb ALLOCATOR_LAYOUTS + the live 23.0.1
-- console layout). `link` is the allocator pool node's next/previous pointer:
-- link % 0x100000 == linkResidue, sdk = link - sdkFromLink,
-- heapBase = sdk - sdkToHeapBase, heapBase % 0x200000 == heapResidue, and
-- sdk % 0x100000 == sdkResidue. The sdk residue disambiguates layouts that
-- share a link residue (variant-b and variant-b-shift2000 both have 0xee978).
M.ALLOCATOR_LAYOUTS = {
    {name = "variant-b", linkResidue = 0xee978, sdkFromLink = 0x2978,
     sdkToHeapBase = 0x713000, heapResidue = 0xd9000, sdkResidue = 0xec000},
    {name = "variant-a", linkResidue = 0xd8978, sdkFromLink = 0x978,
     sdkToHeapBase = 0x711000, heapResidue = 0xc7000, sdkResidue = 0xd8000},
    -- Live 23.0.1 console layout: the FS data layout is shifted +0x2000 from
    -- the fs.elf dump (sdk residue 0xee000, heap residue 0xdb000). Verified
    -- from the promotion logs: page=0x54683ee000 -> heap=0x5467cdb000 and
    -- page=0x46415ee000 -> array=0x46411ad000 = heap + 0x2d2000. The anchor
    -- node's next is sdk + 0x978 (residue 0xee978), not sdk + 0x2978.
    {name = "variant-b-shift2000", linkResidue = 0xee978, sdkFromLink = 0x978,
     sdkToHeapBase = 0x713000, heapResidue = 0xdb000, sdkResidue = 0xee000},
}

function M.allocator_header(heap_base)
    return P.u64s(M.TOTAL_PAGES) .. P.u64s(heap_base + M.PAGE_TO_SPAN_OFFSET)
        .. P.u64s(heap_base + M.PAGE_CLASS_OFFSET)
end

-- The metadata page that metadata_window_from_next(link) resolves to.
function M.link_page(link)
    local block_off = link % 0x4000
    local length = (block_off >= 0x1000) and 0x1000 or 0x4000
    return math_floor(link / length) * length
end

-- Derive the fsp-srv SDK base and allocator heap base from a pool link pointer.
-- The derived sdk must equal the metadata page the link resolves to; this
-- disambiguates variant-b (sdkFromLink 0x2978) from variant-b-shift2000
-- (sdkFromLink 0x978), which share the same link residue 0xee978.
function M.derive_layout(link)
    if type(link) ~= "number" or link <= 0 then return nil end
    local page = M.link_page(link)
    for _, profile in ipairs(M.ALLOCATOR_LAYOUTS) do
        if (link % 0x100000) == profile.linkResidue then
            local sdk = link - profile.sdkFromLink
            local heap_base = sdk - profile.sdkToHeapBase
            if sdk == page and heap_base > 0 and
               (heap_base % 0x200000) == profile.heapResidue and
               (profile.sdkResidue == nil or (sdk % 0x100000) == profile.sdkResidue) then
                return {profile = profile.name, sdk = sdk, heapBase = heap_base}
            end
        end
    end
    return nil
end

-- Derive the allocator heap base from the fsp-srv SDK base (the metadata
-- anchor). Both known layouts are tried; the residue check selects one.
function M.derive_from_sdk(sdk_base)
    if type(sdk_base) ~= "number" or sdk_base <= 0 then return nil end
    for _, profile in ipairs(M.ALLOCATOR_LAYOUTS) do
        local heap_base = sdk_base - profile.sdkToHeapBase
        if heap_base > 0 and (heap_base % 0x200000) == profile.heapResidue and
           (profile.sdkResidue == nil or (sdk_base % 0x100000) == profile.sdkResidue) then
            return {profile = profile.name, sdk = sdk_base, heapBase = heap_base}
        end
    end
    return nil
end

-- Verify the 24-byte allocator header in an index snapshot.
function M.verify_index(index_bytes, heap_base)
    if type(index_bytes) ~= "string" or #index_bytes < 24 then
        return false, "index too short"
    end
    local pages = P.u64(index_bytes, 0)
    local span_ptr = P.u64(index_bytes, 8)
    local class_ptr = P.u64(index_bytes, 16)
    if pages ~= M.TOTAL_PAGES then return false, "pages=" .. tostring(pages) end
    if span_ptr ~= heap_base + M.PAGE_TO_SPAN_OFFSET then return false, "span-table" end
    if class_ptr ~= heap_base + M.PAGE_CLASS_OFFSET then return false, "class-table" end
    if #index_bytes < M.PAGE_CLASS_OFFSET + pages then return false, "index truncated" end
    return true, ""
end

-- Return the sorted start addresses of every span whose first page has
-- `page_class` (port of ns2jb classSpanStarts).
function M.class_span_starts(index_bytes, heap_base, page_class)
    local ok, why = M.verify_index(index_bytes, heap_base)
    if not ok then return nil, why end
    local pages = M.TOTAL_PAGES
    local heap_end = heap_base + pages * M.PAGE_SIZE
    local seen, spans = {}, {}
    for page = 0, pages - 1 do
        local cls = P.u8(index_bytes, M.PAGE_CLASS_OFFSET + page)
        if cls == page_class then
            local ptr = P.u64(index_bytes, M.PAGE_TO_SPAN_OFFSET + page * 8)
            if ptr < heap_base or (ptr + 0x70) > heap_end then
                return nil, str_format("page %d has invalid span 0x%x", page, ptr)
            end
            if not seen[ptr] then
                seen[ptr] = true
                spans[#spans + 1] = heap_base + page * M.PAGE_SIZE
            end
        end
    end
    table.sort(spans)
    return spans, ""
end

-- Read the allocator index through a retained read function and return the
-- verified layout plus class-51/55 span lists.
function M.probe(read_fn, sdk_base, log)
    local layout = M.derive_from_sdk(sdk_base)
    if not layout then
        if log then log(str_format("ALLOC: no known layout for sdk=0x%x", sdk_base or 0)) end
        return {ok = false, reason = "unknown-layout"}
    end
    local ok_read, index_bytes = pcall(read_fn, layout.heapBase, M.INDEX_BYTES)
    if not ok_read or type(index_bytes) ~= "string" then
        if log then log("ALLOC: index read failed: " .. tostring(index_bytes)) end
        return {ok = false, reason = "index-read-failed", layout = layout}
    end
    local ok, why = M.verify_index(index_bytes, layout.heapBase)
    if not ok then
        if log then log("ALLOC: index header rejected (" .. tostring(why) .. ")") end
        return {ok = false, reason = why, layout = layout}
    end
    local spans51, err51 = M.class_span_starts(index_bytes, layout.heapBase, 51)
    local spans55, err55 = M.class_span_starts(index_bytes, layout.heapBase, 55)
    if not spans51 or not spans55 then
        if log then log("ALLOC: class walk failed (" .. tostring(err51 or err55) .. ")") end
        return {ok = false, reason = "class-walk-failed", layout = layout}
    end
    if log then
        log(str_format("ALLOC: layout=%s sdk=0x%x heap=0x%x class51=%d class55=%d",
            layout.profile, layout.sdk, layout.heapBase, #spans51, #spans55))
    end
    return {ok = true, layout = layout, index = index_bytes,
            spans51 = spans51, spans55 = spans55}
end

-- ---------------------------------------------------------------------------
-- CivSwitchFS "Ultima Fury" fs-wave-geometry snapshot: module base from the
-- root vptr + allocator state layout.
-- ---------------------------------------------------------------------------
-- ROOT_VTABLE_OFFSET: moduleBase = rootVptr - 0x2b1420 (must be page-aligned).
-- STATE_OFFSET: the allocator state (heap base) = moduleBase + 0xad9000 in
-- the fs.elf dump; the live 23.0.1 console layout is shifted +0x2000
-- (variant-b-shift2000, heap residue 0xdb000), so both are probed.
-- State (0xa40 bytes): nbPages +0x00, pageTable +0x08, classTable +0x10,
-- bins +0x58 (255 x u64), overflow bin +0x850, bitmap +0x858 (4 words),
-- class heads +0x878 (57 x u64); page table +0xa40, class map +0x3a40.
-- Signature: nbPages == 0x600, pageTable == state + 0xa40,
-- classTable == state + 0x3a40.
M.ROOT_VTABLE_OFFSET  = 0x2b1420
M.STATE_OFFSET        = 0xad9000
M.STATE_SHIFT         = 0x2000
M.STATE_BYTES         = 0xa40
M.BINS_OFFSET         = 0x58
M.EXACT_BINS          = 255
M.OVERFLOW_BIN_OFFSET = 0x850
M.BITMAP_OFFSET       = 0x858
M.BITMAP_WORDS        = 4
M.CLASS_HEADS_OFFSET  = 0x878
M.CLASS_COUNT         = 57
M.SLAB_NODE_BYTES     = 0x50
M.POOL_PAGES          = 0x600
M.POOL_BYTES          = 0x600000
M.ALLOCATOR_OBJECT_OFFSET = 0x2ba130

function M.derive_module_base(root_vptr)
    if type(root_vptr) ~= "number" or root_vptr <= 0 then return nil end
    local base = root_vptr - M.ROOT_VTABLE_OFFSET
    if base <= 0 or (base % 0x1000) ~= 0 then return nil end
    return base
end

function M.parse_state(bytes)
    if type(bytes) ~= "string" or #bytes < M.STATE_BYTES then
        return {ok = false, reason = "short-state-read"}
    end
    local bins = {}
    for i = 0, M.EXACT_BINS - 1 do bins[i + 1] = P.u64(bytes, M.BINS_OFFSET + i * 8) end
    local bitmap = {}
    for i = 0, M.BITMAP_WORDS - 1 do bitmap[i + 1] = P.u64(bytes, M.BITMAP_OFFSET + i * 8) end
    local heads = {}
    for i = 0, M.CLASS_COUNT - 1 do heads[i + 1] = P.u64(bytes, M.CLASS_HEADS_OFFSET + i * 8) end
    return {
        ok         = true,
        nbPages    = P.u64(bytes, 0),
        pageTable  = P.u64(bytes, 8),
        classTable = P.u64(bytes, 16),
        bins       = bins,
        overflowBin = P.u64(bytes, M.OVERFLOW_BIN_OFFSET),
        bitmap     = bitmap,
        heads      = heads,
    }
end

function M.verify_state(state, state_addr)
    if not state or not state.ok then return false, "unreadable" end
    if state.nbPages ~= M.POOL_PAGES then return false, "pages=" .. tostring(state.nbPages) end
    if state.pageTable ~= state_addr + M.PAGE_TO_SPAN_OFFSET then return false, "page-table" end
    if state.classTable ~= state_addr + M.PAGE_CLASS_OFFSET then return false, "class-table" end
    return true, ""
end

-- Read the allocator state through a retained read function. Tries the
-- CivSwitchFS state address (moduleBase + 0xad9000), the live shift2000
-- variant (+0xadb000) and the dump's allocator object (moduleBase + 0x2ba130,
-- whose pageTable/classTable point at heapBase + 0xa40 / +0x3a40).
function M.probe_state(read_fn, root_vptr, log)
    local module_base = M.derive_module_base(root_vptr)
    if not module_base then
        if log then log(str_format("ALLOC: root vptr 0x%x rejected", root_vptr or 0)) end
        return {ok = false, reason = "root-vptr-rejected"}
    end
    local candidates = {
        {name = "state", addr = module_base + M.STATE_OFFSET},
        {name = "state-shift2000", addr = module_base + M.STATE_OFFSET + M.STATE_SHIFT},
        {name = "allocator-object", addr = module_base + M.ALLOCATOR_OBJECT_OFFSET},
    }
    for _, cand in ipairs(candidates) do
        local ok_read, bytes = pcall(read_fn, cand.addr, M.STATE_BYTES)
        if ok_read and type(bytes) == "string" then
            local state = M.parse_state(bytes)
            local ok, why = M.verify_state(state, cand.addr)
            if ok then
                if log then
                    log(str_format("ALLOC: state=%s module=0x%x stateAddr=0x%x heap=0x%x pages=0x%x",
                        cand.name, module_base, cand.addr, cand.addr, state.nbPages))
                end
                return {ok = true, moduleBase = module_base, stateAddr = cand.addr,
                        heapBase = cand.addr, state = state, name = cand.name}
            end
            -- The dump's allocator object holds the page/class table pointers
            -- at heapBase + 0xa40 / +0x3a40 rather than at object + 0xa40.
            if state.ok and state.nbPages == M.POOL_PAGES and
               state.pageTable > M.PAGE_TO_SPAN_OFFSET and
               state.classTable == (state.pageTable - M.PAGE_TO_SPAN_OFFSET + M.PAGE_CLASS_OFFSET) then
                local heap_base = state.pageTable - M.PAGE_TO_SPAN_OFFSET
                if log then
                    log(str_format("ALLOC: state=%s module=0x%x stateAddr=0x%x heap=0x%x pages=0x%x",
                        cand.name, module_base, cand.addr, heap_base, state.nbPages))
                end
                return {ok = true, moduleBase = module_base, stateAddr = cand.addr,
                        heapBase = heap_base, state = state, name = cand.name}
            end
            if log then
                log(str_format("ALLOC: state %s @0x%x rejected (%s)", cand.name, cand.addr, why))
            end
        end
    end
    return {ok = false, reason = "state-signature", moduleBase = module_base}
end

-- Probe the allocator index through a retained read function and log whether
-- the retained array/owner fall in the class-51/55 spans. Stores the result in
-- _G.S2_ALLOC_PROBE for the post-promotion pause summary.
function M.probe_retained(read_fn, sdk_base, array_addr, owner_addr, log, root_vptr)
    local probe = M.probe(read_fn, sdk_base, log)
    if probe.ok then
        local array_in_51 = M.in_span_range(probe.spans51, array_addr, 0x1000)
        local owner_in_55 = M.in_span_range(probe.spans55, owner_addr, 0x3000)
        probe.arrayInClass51 = array_in_51
        probe.ownerInClass55 = owner_in_55
        if log then
            log(str_format("ALLOC: array=0x%x inClass51=%s owner=0x%x inClass55=%s",
                array_addr or 0, tostring(array_in_51), owner_addr or 0, tostring(owner_in_55)))
        end
    end
    if root_vptr then
        local ok_state, state_probe = pcall(M.probe_state, read_fn, root_vptr, log)
        if ok_state and state_probe then probe.state = state_probe end
    end
    _G.S2_ALLOC_PROBE = probe
    return probe
end

-- True when `address` is the start of one of the spans in `spans`.
function M.in_spans(spans, address)
    if not spans then return false end
    for i = 1, #spans do
        if spans[i] == address then return true end
    end
    return false
end

-- True when `address` lies inside any span in `spans` (span_size bytes each).
function M.in_span_range(spans, address, span_size)
    if not spans then return false end
    span_size = span_size or 0x1000
    for i = 1, #spans do
        if address >= spans[i] and address < (spans[i] + span_size) then
            return true
        end
    end
    return false
end

return M
