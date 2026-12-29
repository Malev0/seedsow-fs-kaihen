-- s2_regime.lua — CivSwitchFS "Ultima Fury" regime gate
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- Reads the buffer-manager level (counter 3 = 1-based word 4 of the cmd-1009
-- vector) before the attempts. When it sits above REGIME_TARGET_C3 the gate
-- drains it with bounded dirty-write cycles:
--   1. cache-mount pass: <= 8 cycles of one 1 MiB file on the game's writable
--      cache mount (write dirty + commit), tree deleted at the end; the first
--      transaction parks ~56-60 pages in region A and the pages stay held.
--   2. write-park battery: <= 8 cycles of one 7 MiB file on the save (write
--      dirty + commit), kept on the save until the run's teardown; bounded by
--      the save-space guard.
-- A boot already in the band runs zero cycles and reports played=false.
-- The retry drain replays the pass before a retry whose readback did not
-- confirm the alias (no purge, files named p<N>-drain*).

local P = require("s2_prim")

local M = {}

local REGIME_DIR = "/NS2_REGIME"
local CACHE_DRAIN_DIR = "/NS2_CACHE_DRAIN"

local str_format = string.format
local math_floor = math.floor

-- Counter 3 is the 0-based word 3; read_allocation_counters returns 1-based
-- words, so counters[4] is counter 3.
local function level_of(counters)
    return counters and counters[4] or nil
end

local function tree_exists(fs, handle, path)
    local e = fs.ipc_get_entry_type(handle, path)
    return e.transport == 0 and e.result == 0
end

local function purge_tree(rt, fs, mount, path)
    local session = fs.clone_object(mount.handle, mount.objId)
    if session == 0 then return false end
    local existed = tree_exists(fs, session, path)
    if existed then
        fs.remove_scratch_tree(session, path)
    end
    rt.close_handle(session)
    return existed
end

-- One dirty-write cycle: create the file, write it dirty, commit.
local function write_cycle(fs, session, path, bytes, buf, pkt)
    local rc, tx = fs.ipc_create_file(session, path, bytes)
    if tx ~= 0 or rc ~= 0 then
        return nil, str_format("create=0x%x", rc or 0)
    end
    if not fs.write_dirty_data(session, path, bytes, buf, pkt) then
        return nil, "write"
    end
    local crc, ctx = fs.ipc_commit(session)
    if ctx ~= 0 or crc ~= 0 then
        return nil, str_format("commit=%d/%d", ctx or 0, crc or 0)
    end
    return true
end

-- Cache-mount pass: 1 MiB files, <= REGIME_CACHE_MAX_CYCLES cycles, tree
-- deleted at the end. Returns the final level and the cycle count.
local function run_cache_pass(rt, fs, config, root_session, pkt_buf, target, level, log)
    local cache_mount = rt.get_mount_handle("cache")
    if not cache_mount then
        log("REGIME CACHE: no cache mount; the save cycles close the window")
        return level, 0
    end
    local file_bytes = config.REGIME_CACHE_FILE_BYTES or 0x100000
    if file_bytes <= 0 or file_bytes > 0x100000 then
        log(str_format("REGIME CACHE: refused file size %d", file_bytes))
        return level, 0
    end
    local max_cycles = config.REGIME_CACHE_MAX_CYCLES or 8
    local free_guard = config.REGIME_CACHE_FREE_GUARD_BYTES or 0x800000
    local write_buf = rt.alloc_page(file_bytes + 0x2000)
    local write_pkt = rt.alloc_page(0x2000)
    rt.memset(write_buf, 0x66, file_bytes)

    purge_tree(rt, fs, cache_mount, CACHE_DRAIN_DIR)
    local setup = fs.clone_object(cache_mount.handle, cache_mount.objId)
    if setup == 0 then
        log("REGIME CACHE: clone failed")
        return level, 0
    end
    local rc, tx = fs.ipc_create_directory(setup, CACHE_DRAIN_DIR)
    rt.close_handle(setup)
    if tx ~= 0 or (rc ~= 0 and (rc % 0x400000) ~= 0x402) then
        log(str_format("REGIME CACHE: mkdir refused (0x%x)", rc or 0))
        return level, 0
    end

    local cycles, flat = 0, 0
    for cycle = 0, max_cycles - 1 do
        if level <= target then break end
        local session = fs.clone_object(cache_mount.handle, cache_mount.objId)
        if session == 0 then break end
        local space = fs.ipc_free_space(session, "/")
        if space.error ~= 0 or space.bytes < free_guard then
            rt.close_handle(session)
            log("REGIME CACHE: free-space guard")
            break
        end
        local ok_w, why = write_cycle(fs, session, CACHE_DRAIN_DIR .. "/park" .. cycle,
            file_bytes, write_buf, write_pkt)
        rt.close_handle(session)
        if not ok_w then
            log(str_format("REGIME CACHE: stopped (%s) at 0x%x", tostring(why), level))
            break
        end
        cycles = cycles + 1
        local after = fs.read_allocation_counters(root_session, pkt_buf)
        local next_level = level_of(after)
        if not next_level then break end
        if level - next_level < 0x1000 then flat = flat + 1 else flat = 0 end
        log(str_format("REGIME CACHE: cycle %d/%d level 0x%x -> 0x%x",
            cycle + 1, max_cycles, level, next_level))
        level = next_level
        if flat >= 2 then break end
    end

    purge_tree(rt, fs, cache_mount, CACHE_DRAIN_DIR)
    local after_td = fs.read_allocation_counters(root_session, pkt_buf)
    local final_level = level_of(after_td)
    if final_level then level = final_level end
    if cycles > 0 then
        log(str_format("REGIME CACHE: %d cycle(s), level -> 0x%x", cycles, level))
    end
    return level, cycles
end

-- Write-park battery: 7 MiB files on the save, <= REGIME_DRAIN_MAX_CYCLES
-- cycles, kept on the save until the teardown. Returns the final level and the
-- cycle count.
local function run_save_pass(rt, fs, config, root_session, pkt_buf, save_mount,
    target, level, file_base, log)
    local write_bytes = config.REGIME_DRAIN_FILE_BYTES or 0x700000
    local max_cycles = config.REGIME_DRAIN_MAX_CYCLES or 8
    local save_guard = config.REGIME_DRAIN_SAVE_GUARD_BYTES or 0x1000000
    local write_buf = rt.alloc_page(write_bytes + 0x2000)
    local write_pkt = rt.alloc_page(0x2000)
    rt.memset(write_buf, 0x66, write_bytes)

    local cycles, guard_stop = 0, false
    for cycle = 0, max_cycles - 1 do
        if level <= target or guard_stop then break end
        local session = fs.clone_object(save_mount.handle, save_mount.objId)
        if session == 0 then break end
        -- Check the save-space guard BEFORE the cycle so the dirty file the
        -- setup needs (7 MiB + 4 MiB margin) always fits after the park.
        local space = fs.ipc_free_space(session, "/")
        if space.error ~= 0 or space.bytes < (save_guard + write_bytes) then
            rt.close_handle(session)
            log("REGIME DRAIN: save-space guard")
            break
        end
        local rc, tx = fs.ipc_create_directory(session, REGIME_DIR)
        if tx ~= 0 or (rc ~= 0 and (rc % 0x400000) ~= 0x402) then
            rt.close_handle(session)
            break
        end
        local ok_w, why = write_cycle(fs, session, REGIME_DIR .. "/" .. file_base .. cycle,
            write_bytes, write_buf, write_pkt)
        if not ok_w then
            rt.close_handle(session)
            log(str_format("REGIME DRAIN: stopped (%s) at 0x%x", tostring(why), level))
            break
        end
        cycles = cycles + 1
        local after = fs.read_allocation_counters(root_session, pkt_buf)
        local next_level = level_of(after)
        rt.close_handle(session)
        if not next_level then break end
        log(str_format("REGIME DRAIN: cycle %d/%d level 0x%x -> 0x%x",
            cycle + 1, max_cycles, level, next_level))
        level = next_level
    end
    return level, cycles
end

-- Run one drain pass. `opts.retry` = true for the mid-run retry drain (no
-- purge, files named after the pass); false for the boot gate.
function M.run(rt, fs, config, log_fn, opts)
    local function log(msg) if log_fn then log_fn(msg) end end
    opts = opts or {}
    local retry = opts.retry == true
    local file_base = opts.fileBase or "drain"
    local target = config.REGIME_TARGET_C3
    local prefix = retry and "REGIME RETRY" or "REGIME GATE"
    if not target or target < 0 then
        return {ok = true, skipped = "bad-target", played = false}
    end

    local root_session = fs.open_fsp_session()
    if root_session == 0 then
        return {ok = false, error = "fsp-session-open-failed", played = false}
    end
    local pkt_buf = rt.alloc_page(0x2000)
    local save_mount = rt.get_mount_handle("save")
    if not save_mount then
        rt.close_handle(root_session)
        return {ok = false, error = "save-mount-unavailable", played = false}
    end

    if not retry then
        purge_tree(rt, fs, save_mount, REGIME_DIR)
    end

    local before = fs.read_allocation_counters(root_session, pkt_buf)
    local level_start = level_of(before)
    if not level_start then
        rt.close_handle(root_session)
        return {ok = false, error = "counters-unavailable", played = false}
    end
    if level_start <= target then
        log(str_format("%s: level=0x%x target=0x%x already in band", prefix, level_start, target))
        rt.close_handle(root_session)
        return {ok = true, level = level_start, cycles = 0, cacheCycles = 0,
                played = false, reachedBand = true}
    end
    log(str_format("%s: level=0x%x target=0x%x (%d pages above)", prefix, level_start, target,
        math_floor((level_start - target) / 0x1000)))

    local level = level_start
    local cache_cycles = 0
    local cache_level, cc = run_cache_pass(rt, fs, config, root_session, pkt_buf, target, level, log)
    level = cache_level
    cache_cycles = cc

    local cycles = 0
    if level > target then
        local save_level, sc = run_save_pass(rt, fs, config, root_session, pkt_buf,
            save_mount, target, level, file_base, log)
        level = save_level
        cycles = sc
    end

    local reached = level <= target
    log(str_format("%s: %s level=0x%x (start 0x%x, cache=%d save=%d)", prefix,
        reached and "reached band" or "cap exhausted", level, level_start, cache_cycles, cycles))
    rt.close_handle(root_session)
    return {ok = true, level = level, levelStart = level_start, cycles = cycles,
            cacheCycles = cache_cycles, reachedBand = reached, played = true}
end

-- Teardown: return the parked save files (one recursive delete + commit).
function M.cleanup(rt, fs, config, log_fn)
    local function log(msg) if log_fn then log_fn(msg) end end
    local root_session = fs.open_fsp_session()
    if root_session == 0 then return end
    local save_mount = rt.get_mount_handle("save")
    if not save_mount then rt.close_handle(root_session) return end
    local session = fs.clone_object(save_mount.handle, save_mount.objId)
    if session ~= 0 then
        if tree_exists(fs, session, REGIME_DIR) then
            fs.remove_scratch_tree(session, REGIME_DIR)
            log("REGIME DRAIN: parked files returned to the save")
        end
        rt.close_handle(session)
    end
    rt.close_handle(root_session)
end

return M
