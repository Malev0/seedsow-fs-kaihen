-- s2_freeze.lua — CivSwitchFS "Ultima Fury" game-thread freeze
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- Pauses the game's nn::os threads with svcSetThreadActivity(handle, 1) so the
-- game's own FS traffic cannot move the page heap while the waves run, and
-- resumes them with svcSetThreadActivity(handle, 0). The caller's own thread is
-- refused by the kernel with ResultBusy (0xFA01), as is one refractory
-- background worker; the busy handles are remembered and skipped in later
-- freezes.
--
-- Thread list: SDK + THREAD_MANAGER_PTR -> manager; list head manager + 0xF8
-- (sentinel = manager + 0xF8); node + 0 = next; node + 0x1B0 = thread handle;
-- walk limit 64. svcSetThreadActivity is the SDK wrapper at 0x168d0c (the
-- CivSwitchFS runtime scan for svc #0x32 + ret near SVC_GetThreadPriority
-- resolves to the same wrapper on this build).

local P = require("s2_prim")

local M = {}

local THREAD_ACTIVITY_RUNNABLE = 0
local THREAD_ACTIVITY_PAUSED   = 1
local THREAD_ACTIVITY_BUSY     = 0xFA01
local THREAD_WALK_LIMIT        = 64

-- Handles that answered ResultBusy; skipped in later freezes of this run.
local BUSY = {}

local function walk_threads(rt)
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    local manager = rt.rd_u64(SDK + O.THREAD_MANAGER_PTR)
    if manager == 0 then return nil end
    local sentinel = manager + 0xF8
    local seen, threads = {}, {}
    local node = rt.rd_u64(manager + 0xF8)
    local visited = 0
    while visited < THREAD_WALK_LIMIT and node ~= sentinel and node ~= 0 do
        if seen[node] then break end
        seen[node] = true
        local handle = rt.rd_u32(node + 0x1B0)
        local next_node = rt.rd_u64(node)
        if handle > 0 and handle < 0xFFFF8000 then
            threads[#threads + 1] = {handle = handle, node = node}
        end
        node = next_node
        visited = visited + 1
    end
    return threads
end

function M.freeze(rt, log_fn)
    local function log(msg) if log_fn then log_fn(msg) end end
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    local activity = SDK + O.SET_THREAD_ACTIVITY
    local threads = walk_threads(rt)
    if not threads then
        log("FREEZE: thread list unreadable")
        return {ok = false, paused = {}}
    end
    local paused, refused, skipped = {}, 0, 0
    for _, t in ipairs(threads) do
        if BUSY[t.handle] then
            skipped = skipped + 1
        else
            local rc = P.u32_norm(rt.N.call_deep(activity, t.handle, THREAD_ACTIVITY_PAUSED, 0, 0, 0))
            if rc == 0 then
                paused[#paused + 1] = t.handle
            else
                refused = refused + 1
                if rc == THREAD_ACTIVITY_BUSY then BUSY[t.handle] = true end
            end
        end
    end
    log(string.format("FREEZE: paused=%d refused=%d skipped=%d nodes=%d",
        #paused, refused, skipped, #threads))
    return {ok = true, paused = paused}
end

function M.thaw(rt, frozen, log_fn)
    local function log(msg) if log_fn then log_fn(msg) end end
    if not frozen or not frozen.paused or #frozen.paused == 0 then return end
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    local activity = SDK + O.SET_THREAD_ACTIVITY
    local resumed, failed = 0, 0
    for _, handle in ipairs(frozen.paused) do
        local rc = P.u32_norm(rt.N.call_deep(activity, handle, THREAD_ACTIVITY_RUNNABLE, 0, 0, 0))
        if rc == 0 then resumed = resumed + 1 else failed = failed + 1 end
    end
    log(string.format("FREEZE: thaw resumed=%d failed=%d", resumed, failed))
end

return M
