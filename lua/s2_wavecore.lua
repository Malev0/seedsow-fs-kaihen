-- s2_wavecore.lua — 13-worker wave execution and frame result access
-- Target: Switch 2 (Ounce) — Seedsow Lullaby (Artemis Lua 5.1 VM)
--
-- Split out of s2_race.lua to keep each module under the 32,000-byte source cap.
-- Owns everything that touches a built worker frame: gate (LightEvent) reset,
-- frame snapshot restore, per-call result readback, and pthread create/join.

local P = require("s2_prim")
local FS = require("s2_fs")
local GUARD = nil
pcall(function() GUARD = require("s2_guard") end)

local W = {}

-- Direct console trace was removed: Artemis renders at frame boundaries, so
-- anything printed inside a phase is invisible until the phase returns. A hang
-- inside a phase therefore produces no trace at all, which is why this file no
-- longer tries to report progress.

local function wave_offsets(rt)
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    return {
        EVENT_INIT   = SDK + O.EVENT_INIT,
        EVENT_SIGNAL = SDK + O.EVENT_SIGNAL,
        PTHREAD_CREATE = SDK + O.PTHREAD_CREATE,
        PTHREAD_JOIN   = SDK + O.PTHREAD_JOIN,
        LONGJMP        = SDK + O.LONGJMP,
    }
end

-- Initialize/clear the four LightEventType gates before a wave.
function W.reset_gates(rt, gates)
    local off = wave_offsets(rt)
    rt.memset(gates.block, 0, 0x1000)
    for _, g in ipairs({gates.masterGate, gates.bottleneckDoneGate,
                        gates.groupReleasedGate, gates.guardLaunchedGate}) do
        rt.N.call_deep(off.EVENT_INIT, g, 0, 0, 0, 0)
    end
end

-- Restore packets, gates and worker frames from their RAM snapshots.
function W.reset_wave_state(rt, setup)
    W.reset_gates(rt, setup.gates)
    for i = 1, 13 do
        rt.memset(setup.REQ[i], 0, 0x200)
        rt.wr(setup.REQ[i], setup.reqStrs[i])
    end
    rt.memset(setup.clearPkt, 0, 0x200)
    rt.wr(setup.clearPkt, setup.pinStr1009)
    rt.memset(setup.prePkt, 0, 0x200)
    rt.wr(setup.prePkt, setup.pinStr1009)
    if setup.nativeAcctPkt and setup.nativeAcctStr then
        rt.memset(setup.nativeAcctPkt, 0, 0x200)
        rt.wr(setup.nativeAcctPkt, setup.nativeAcctStr)
    end

    local workers = setup.waveData.workers
    for i = 1, 13 do
        local w = workers[i]
        rt.memcpy(w.base, w.snapshot, w.proof.bytes)
    end
end

-- Build the trigger worker's native accounting check steps (ported from
-- ns2jb's trigger worker). The release worker has already sent pin/clear/pre
-- and closed the reservation group; the trigger verifies those replies and
-- (optionally) its own cmd-1009 reply before sending the payload. Any failed
-- check blanks the payload with a one-byte zero copy.
-- Returns the step list and the 0-based logical indices of each check result.
function W.build_native_check_steps(rt, config, gates, pre_pkt, clear_pkt, pin_pkt,
    trigger_buf, root_session, native_acct_pkt)
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    local SEND_USER        = SDK + O.SVC_SEND_SYNC_USER
    local MEMCPY           = SDK + O.MEMCPY
    local EQUAL64          = SDK + O.EQUAL64
    local MEMORY_EQUAL64   = SDK + O.MEMORY_EQUAL64
    local AND32            = SDK + O.AND32
    local MEMORY_ZERO32    = SDK + O.MEMORY_ZERO32
    local MEMORY_NONZERO32 = SDK + O.MEMORY_NONZERO32

    local steps = {}
    local function push(step)
        steps[#steps + 1] = step
        return #steps - 1
    end
    local function call(fn, a1, a2, a3, a4)
        return {fn = fn, args = {a1 or 0, a2 or 0, a3 or 0, a4 or 0}}
    end
    local function send(pkt, h)
        return {fn = SEND_USER, args = {pkt, 0x1000, h, 0}, is_send = true, pkt = pkt}
    end
    local function mcpy(dst, src, len)
        return {fn = MEMCPY, args = {dst, src, len, 0}}
    end

    -- Reply layout (verified on hardware): no pid header, so the CMIF header
    -- starts at +16, the result is at +24, and the cmd-200 move handle is at +12.
    local pre_result_good = push(call(MEMORY_ZERO32, pre_pkt + 24))
    local clear_result_good = push(call(MEMORY_ZERO32, clear_pkt + 24))
    local pin_result_good = push(call(MEMORY_ZERO32, pin_pkt + 24))
    local handle_nonzero = push(call(MEMORY_NONZERO32, pin_pkt + 12))
    local handle_zero = push(call(EQUAL64, {result = handle_nonzero}, 0))
    local handle_bad = push(call(AND32, {result = handle_zero},
        {u32 = gates.createPinFlag}))
    local handle_good = push(call(EQUAL64, {result = handle_bad}, 0))
    local all_good = pre_result_good
    all_good = push(call(AND32, {result = all_good}, {result = clear_result_good}))
    all_good = push(call(AND32, {result = all_good}, {result = pin_result_good}))
    all_good = push(call(AND32, {result = all_good}, {result = handle_good}))

    local acct_transport_good, acct_result_good = nil, nil
    if config.NATIVE_ACCOUNTING_PROBE then
        local acct_send = push(send(native_acct_pkt, root_session))
        acct_transport_good = push(call(EQUAL64, {result = acct_send}, 0))
        acct_result_good = push(call(MEMORY_ZERO32, native_acct_pkt + 24))
        all_good = push(call(AND32, {result = all_good}, {result = acct_transport_good}))
        all_good = push(call(AND32, {result = all_good}, {result = acct_result_good}))
    end

    local pre_free_good = nil
    if config.NATIVE_ACCOUNTING_EXACT then
        local pre_free_match = push(call(MEMORY_EQUAL64, pre_pkt + 72,
            gates.expectedPreFree))
        local pre_free_mismatch = push(call(EQUAL64, {result = pre_free_match}, 0))
        local pre_free_bad = push(call(AND32, {result = pre_free_mismatch},
            {u32 = gates.checkPreFreeFlag}))
        pre_free_good = push(call(EQUAL64, {result = pre_free_bad}, 0))
        all_good = push(call(AND32, {result = all_good}, {result = pre_free_good}))
    end

    local any_bad = push(call(EQUAL64, {result = all_good}, 0))
    push(mcpy(trigger_buf, gates.zeroByte, {result = any_bad}))
    return steps, {
        preResultGood     = pre_result_good,
        clearResultGood   = clear_result_good,
        pinResultGood     = pin_result_good,
        handleGood        = handle_good,
        acctTransportGood = acct_transport_good,
        acctResultGood    = acct_result_good,
        preFreeGood       = pre_free_good,
        allGood           = all_good,
        anyBad            = any_bad,
    }
end

-- Read the trigger worker's native accounting check results.
function W.read_native_check(rt, setup)
    local nc = setup.waveData and setup.waveData.nativeCheck
    if not nc then return nil end
    local w13 = setup.waveData.workers[13]
    local function read(idx)
        if idx == nil then return nil end
        return W.read_logical_result(rt, w13, idx)
    end
    return {
        preResultGood     = read(nc.preResultGood),
        clearResultGood   = read(nc.clearResultGood),
        pinResultGood     = read(nc.pinResultGood),
        handleGood        = read(nc.handleGood),
        acctTransportGood = read(nc.acctTransportGood),
        acctResultGood    = read(nc.acctResultGood),
        preFreeGood       = read(nc.preFreeGood),
        allGood           = read(nc.allGood),
        anyBad            = read(nc.anyBad),
    }
end

-- One-line summary of the trigger worker's native accounting check results.
function W.format_native_check(n)
    if not n then return "NATIVE: none" end
    return string.format("NATIVE: pre=%s clear=%s pin=%s handle=%s acct=%s/%s free=%s all=%s bad=%s",
        tostring(n.preResultGood), tostring(n.clearResultGood),
        tostring(n.pinResultGood), tostring(n.handleGood),
        tostring(n.acctTransportGood), tostring(n.acctResultGood),
        tostring(n.preFreeGood), tostring(n.allGood), tostring(n.anyBad))
end

-- Post-promotion pause: print the diagnostics the operator needs to report,
-- then wait for A (13) to continue. MINUS (114) is handled by should_stop.
function W.pause_summary(campaign_state, log)
    log("=== PAUSE: diagnostics for the operator ===")
    if campaign_state and campaign_state.lastPin then
        local p = campaign_state.lastPin
        log(string.format("PIN: core=%s mask=%s pinned=%s/13 prio=%s..%s set=%s",
            tostring(p.core), tostring(p.mask), tostring(p.pinned),
            tostring(p.basePriority), tostring((p.basePriority or 0) + 12),
            tostring(p.prioSet)))
    end
    if campaign_state and campaign_state.lastNative then
        log(W.format_native_check(campaign_state.lastNative))
    end
    local ap = _G.S2_ALLOC_PROBE
    if ap then
        if ap.ok then
            log(string.format("ALLOC: layout=%s sdk=0x%x heap=0x%x class51=%d class55=%d arrayIn51=%s ownerIn55=%s",
                ap.layout.profile, ap.layout.sdk, ap.layout.heapBase,
                #ap.spans51, #ap.spans55,
                tostring(ap.arrayInClass51), tostring(ap.ownerInClass55)))
        else
            log("ALLOC: probe failed (" .. tostring(ap.reason) .. ")")
        end
    else
        log("ALLOC: probe not run")
    end
    log("PAUSE: press A to continue to Stage C")
end

local pause_was_down = false
function W.pause_continue()
    local down = false
    if _G.e and type(_G.e.isDown) == "function" then
        local ok_a, down_a = pcall(_G.e.isDown, _G.e, 13)
        down = ok_a and down_a
    end
    local pressed = down and not pause_was_down
    pause_was_down = down
    return pressed
end

-- Write the gate words the native check reads before a wave.
function W.configure_native_gates(rt, setup, config, create_pin, group, expected_pre_release_used)
    local gates = setup.gates
    rt.wr_u32(gates.createPinFlag, create_pin and 1 or 0)
    if config.NATIVE_ACCOUNTING_EXACT and expected_pre_release_used and group and group.held then
        rt.wr_u64(gates.expectedPreFree, group.held[6] - expected_pre_release_used)
        rt.wr_u32(gates.checkPreFreeFlag, 1)
    else
        rt.wr_u64(gates.expectedPreFree, 0)
        rt.wr_u32(gates.checkPreFreeFlag, 0)
    end
end

-- Pin all workers to one available core with distinct priorities (commit
-- highest, trigger lowest) so dispatch order is deterministic. Ported from
-- ns2jb's app/affinity.cjs and CivSwitchFS's threads.js.
function W.pin_workers(rt, workers, config, log)
    local SDK = rt.SDK
    local O   = P.OFFSETS.SDK
    local SET_CORE_MASK = SDK + O.SET_THREAD_CORE_MASK
    local SET_PRIO      = SDK + O.PTHREAD_SETPRIO
    local AVAILABLE     = SDK + O.AVAILABLE_CORES

    local avail = P.u32_norm(rt.N.call_deep(AVAILABLE, 0, 0, 0, 0, 0))
    if avail == 0 then
        return {ok = false, reason = "no-available-cores"}
    end
    local core = 0
    while core < 8 and (avail % (2 ^ (core + 1))) < (2 ^ core) do
        core = core + 1
    end
    if core >= 8 then
        return {ok = false, reason = "no-core-bit"}
    end
    local mask = 2 ^ core

    local handles, base_prio = {}, nil
    local pinned = 0
    for i = 1, 13 do
        local w = workers[i]
        if w and w.thread and w.thread ~= 0 then
            local obj = w.thread - (w.thread % 8)
            local handle = rt.rd_u32(obj + 0x1B0)
            handles[i] = handle
            if handle ~= 0 then
                if base_prio == nil then
                    local nn_prio = rt.rd_u16(obj + 0x44)
                    if nn_prio >= 0x8000 then nn_prio = nn_prio - 0x10000 end
                    local pthread_prio = 0x24 - nn_prio
                    if pthread_prio < 5 or pthread_prio > 24 then
                        pthread_prio = 20
                    end
                    base_prio = pthread_prio
                end
                local rc = P.signed_ret(rt.N.call_deep(SET_CORE_MASK, handle, core, mask, 0, 0))
                if rc == 0 then pinned = pinned + 1 end
            end
        end
    end

    local prio_set = 0
    if base_prio then
        for i = 1, 13 do
            local w = workers[i]
            if w and w.thread and w.thread ~= 0 then
                local prio = base_prio + (i - 1)
                if prio > 36 then prio = 36 end
                if prio < 5 then prio = 5 end
                local rc = P.signed_ret(rt.N.call_deep(SET_PRIO, w.thread, prio, 0, 0, 0))
                if rc == 0 then prio_set = prio_set + 1 end
            end
        end
    end

    if log then
        log(string.format("PIN: core=%d mask=0x%x pinned=%d/13 prio=%d..%d set=%d",
            core, mask, pinned, base_prio or 0, (base_prio or 0) + 12, prio_set))
    end
    return {ok = pinned == 13 and prio_set == 13, pinned = pinned,
            prioSet = prio_set, core = core, mask = mask, basePriority = base_prio}
end

-- Read a logical call's 64-bit result from a worker frame (nil if still SENTINEL).
function W.read_logical_result(rt, worker, logical_idx0)
    local native_idx0 = worker.proof.logicalResultIndices[logical_idx0 + 1]
    if not native_idx0 then return nil end
    local cell_addr = worker.base + worker.proof.resultsOffset + native_idx0 * 8
    local raw8 = rt.rd(cell_addr, 8)
    if raw8 == P.SENTINEL_BYTES then return nil end
    return P.u64(raw8, 0)
end

-- Execute one 13-worker wave locally (no network, no host round trips).
function W.execute_wave(rt, setup)
    local N     = rt.N
    local off   = wave_offsets(rt)
    local workers = setup.waveData.workers
    local gates   = setup.gates

    local created = 0
    for i = 1, 13 do
        local w = workers[i]
        rt.wr(w.slot, P.ZERO8 .. P.ZERO8)
        local rc = P.signed_ret(N.call_deep(off.PTHREAD_CREATE, w.slot, 0,
            off.LONGJMP, w.base, 0))
        local th = rt.rd_u64(w.slot)
        if rc == 0 and th > 0 and th < 281474976710656 then
            w.thread = th
            w.joined = false
            created = created + 1
        else
            w.thread = 0
            w.joined = true
            break
        end
    end

    if created < 13 then
        -- Unblock any created workers and join them cleanly.
        N.call_deep(off.EVENT_SIGNAL, gates.masterGate, 0, 0, 0, 0)
        N.call_deep(off.EVENT_SIGNAL, gates.groupReleasedGate, 0, 0, 0, 0)
        N.call_deep(off.EVENT_SIGNAL, gates.guardLaunchedGate, 0, 0, 0, 0)
        N.call_deep(off.EVENT_SIGNAL, gates.bottleneckDoneGate, 0, 0, 0, 0)
        local safe = true
        for i = 1, created do
            local w = workers[i]
            if w.thread ~= 0 then
                local jrc = P.signed_ret(N.call_deep(off.PTHREAD_JOIN, w.thread,
                    w.slot + 8, 0, 0, 0))
                if jrc == 0 then w.joined = true else safe = false end
            end
        end
        return {created = created, started = created, done = 0, joined = 0,
                workerStateSafe = safe}
    end

    local pin_result = nil
    if setup.config and setup.config.PIN_WORKERS then
        pin_result = W.pin_workers(rt, workers, setup.config, setup.log_fn)
    end

    -- Let all 13 pthreads park on masterGate (20 ms settle).
    rt.sleep_ns(20000000)
    local signal_rc = P.u32_norm(N.call_deep(off.EVENT_SIGNAL, gates.masterGate, 0, 0, 0, 0))
    -- Keep the main thread asleep for 30 ms while the workers run the 0..4 ms window.
    rt.sleep_ns(30000000)
    local deadline = rt.now_ms() + 25000

    local done = 0
    while true do
        done = 0
        for i = 1, 13 do
            local w = workers[i]
            local post_tick = W.read_logical_result(rt, w, w.send_li + 1)
            if post_tick ~= nil then done = done + 1 end
        end
        if done == 13 or rt.now_ms() >= deadline then break end
        rt.sleep_ns(1000000)
    end

    local joined = 0
    local safe = true
    for i = 1, 13 do
        local w = workers[i]
        -- Wait for the final cell of worker i before blocking in pthread_join.
        local cell_deadline = rt.now_ms() + 10000
        local last_off = w.proof.resultOffset
        while rt.rd(w.base + last_off, 8) == P.SENTINEL_BYTES and
              rt.now_ms() < cell_deadline do
            rt.sleep_ns(1000000)
        end
        if rt.rd(w.base + last_off, 8) ~= P.SENTINEL_BYTES then
            local jrc = P.signed_ret(N.call_deep(off.PTHREAD_JOIN, w.thread,
                w.slot + 8, 0, 0, 0))
            if jrc == 0 then
                w.joined = true
                joined = joined + 1
            else
                safe = false
            end
        else
            safe = false
        end
    end

    return {
        created         = 13,
        started         = 13,
        done            = done,
        joined          = joined,
        workerStateSafe = safe,
        signalResult    = signal_rc,
        pin             = pin_result,
    }
end

-- Shared NUL-terminated header installer used by alias, bucket-period, metadata
-- pages, and retirement. `analyze_fn` is M.analyze_wave (passed by s2_wave.lua).
function W.install_address_header(rt, fs, setup, config, campaign_state, desired_bytes,
    stage_name, log_fn, should_stop, analyze_fn)
    local function log(msg) if log_fn then log_fn(msg) end end
    local padded = {}
    for i = 1, #desired_bytes do padded[i] = desired_bytes[i] end
    if #padded == 0 or padded[#padded] ~= 0 then
        padded[#padded + 1] = 0
    end

    local ok_plan, steps = pcall(FS.nul_writes, padded)
    if not ok_plan or not steps or #steps == 0 then
        return {ok = false, wavesTotal = 0}
    end

    local waves_total = 0
    local deadline = rt.now_ms() + (config.HEADER_INSTALL_BUDGET_MS or 45000)
    local function out_of_time()
        local now = rt.now_ms()
        if now >= deadline then return true end
        local pd = campaign_state.promotionDeadline
        return pd ~= nil and now >= pd
    end
    for step_idx = 1, #steps do
        if should_stop and should_stop() then return {ok = false, wavesTotal = waves_total} end
        if out_of_time() then
            log(string.format("  %s step %d/%d TIMEOUT (%d waves)", stage_name, step_idx, #steps, waves_total))
            return {ok = false, wavesTotal = waves_total, timedOut = true}
        end
        local step = steps[step_idx]
        local confirmed = false
        local step_attempts = 0

        for _ = 1, config.COPY_BATCHES do
            if confirmed then break end
            for _ = 1, config.MAX_COPY_ATTEMPTS do
                if should_stop and should_stop() then break end
                if out_of_time() then
                    log(string.format("  %s step %d/%d TIMEOUT (%d waves)", stage_name, step_idx, #steps, waves_total))
                    return {ok = false, wavesTotal = waves_total, timedOut = true}
                end
                step_attempts = step_attempts + 1
                waves_total   = waves_total + 1

                if not GUARD.write_dirty(rt, fs, setup, config,
                        campaign_state.dirtyWriteBuf, campaign_state.dirtyWritePkt) then
                    return {ok = false, wavesTotal = waves_total}
                end

                W.reset_wave_state(rt, setup)
                GUARD.configure_payload(rt, setup, config, step.bytes)

                local group = campaign_state.pendingGroup
                if group then campaign_state.pendingGroup = nil
                else group = fs.open_reservation_group(setup.handles.rootSession, setup.pktBuf, 59) end
                if not group.ok then return {ok = false, wavesTotal = waves_total} end

                rt.wr(setup.REQ[10], P.domain_close_object(group.outer))
                rt.wr_u32(setup.gates.groupSessionSlot, group.session)
                rt.wr_u32(setup.gates.triggerHandleSlot, setup.handles.triggerHandle)
                rt.wr(setup.pinPkt, setup.pinStr1009)
                W.configure_native_gates(rt, setup, config, false, group,
                    campaign_state.expectedPreReleaseUsed)

                local wave = W.execute_wave(rt, setup)
                if wave.created < 13 or wave.joined < 13 then
                    fs.close_reservation_group(group, true, setup.pktBuf)
                    campaign_state.workerStateSafe = wave.workerStateSafe
                    return {ok = false, wavesTotal = waves_total}
                end

                local wres = analyze_fn(rt, fs, setup, config, stage_name, wave, group, false, campaign_state)
                if wres.healthProbeSkipped then
                    log(string.format("  %s step %d/%d can=%s: payload may have corrupted fsp-srv; skipping further FS IPC",
                        stage_name, step_idx, step_attempts, tostring(wres.canaryType)))
                    campaign_state.waveRecords[#campaign_state.waveRecords + 1] = {
                        profile = stage_name, preWaveSafe = wres.preWaveSafe,
                        canaryType = wres.canaryType, postHealthy = false,
                        healthProbeSkipped = true, wroteThroughAlias = wres.wroteThroughAlias,
                    }
                    campaign_state.workerStateSafe = false
                    return {ok = false, wavesTotal = waves_total}
                end
                fs.close_reservation_group(group, not wres.releaseWasSent, setup.pktBuf)
                if GUARD then
                    GUARD.accumulate(campaign_state, wres.preWaveSafe,
                        wres.wroteThroughAlias, wres.accounting)
                end
                if wres.wroteThroughAlias then
                    local recs = campaign_state.waveRecords
                    recs[#recs + 1] = {wroteThroughAlias = true,
                        postHealthy = wres.postHealthy}
                end
                if not wres.triggerAborted and wres.shape < 10 then
                    campaign_state.workerStateSafe = false
                    return {ok = false, wavesTotal = waves_total}
                end

                if wres.window and wres.preReleaseUsed and
                   wres.preReleaseUsed >= config.FIELD_MINIMUM_CACHE_HELD and
                   #wres.changedPaths == 0 then
                    confirmed = true
                    log(string.format("  %s step %d/%d confirmed (%d waves)",
                        stage_name, step_idx, #steps, step_attempts))
                    break
                end
                local acc = wres.accounting or {}
                local sc = wres.sendCodes or {}
                log(string.format(
                    "  %s step %d wave %d: win=%s shape=%d margin=%s preUsed=%s changed=[%s] can=%s/%s sc7=%s acc(stable=%s free=%s exp=%s delta=%s) rej=%s",
                    stage_name, step_idx, step_attempts, tostring(wres.window), wres.shape or -1,
                    wres.marginUs and string.format("%.0f", wres.marginUs) or "NA",
                    tostring(wres.preReleaseUsed), table.concat(wres.changedPaths or {}, ","),
                    tostring(wres.canaryType), tostring(wres.canaryResult), tostring(sc[7]),
                    tostring(acc.stable), tostring(acc.free), tostring(acc.expected),
                    tostring(acc.delta), table.concat(wres.rejections or {}, ",")))
            end
        end

        if not confirmed then
            log(string.format("  %s step %d/%d FAIL (%d waves)", stage_name, step_idx, #steps, step_attempts))
            return {ok = false, wavesTotal = waves_total}
        end
    end

    return {ok = true, wavesTotal = waves_total}
end

return W
