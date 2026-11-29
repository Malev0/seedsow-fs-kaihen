#!/usr/bin/env node
'use strict';

// console-only/upload.cjs — Verify and upload the standalone on-console Lua
// modules into the console's save:/ via the launcher HTTP server (port 8080),
// then invoke nn::fs::CommitSaveData("save") to persist to NAND.
//
// The Lua modules are fetched from the rushinz GitLab repo on each upload. If
// the latest main commit differs from the cached commit, all 14 modules are
// downloaded again first.
//
// Adapted from rushinz/seedsow-semi-untethered. The save uses the original
// slot A (Button A): exploita2.lua is uploaded as exploita.lua / exploit1.lua /
// ax_exploita2.lua, exactly as the reference uploader does.
//
// Usage:
//   node console-only/upload.cjs --check
//   node console-only/upload.cjs --host 192.168.1.50
//   node console-only/upload.cjs --ip 192.168.1.50
//   node console-only/upload.cjs
//
// Without --host/--ip the address comes from NS2_CONSOLE or
// tools/console-host.txt. Press Y at the Seedsow launcher first.
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const {consoleHost, writeConsoleHost, FILE: HOST_FILE} = require('../tools/console-host.cjs');
const {FILES, LUA_DIR, sync} = require('./source.cjs');

const UPLOAD_CAP = 32000; // prepared-wire safety cap
// The upload runs against the stock launcher's http.lua, whose BODY_CAP is
// 0x7000 (28,672) on current saves. Stay just under it, like the reference
// uploader; comment/indent stripping brings the larger modules under the cap.
const WIRE_CAP = 28600;

function resolveConsoleHost() {
  const fromEnv = (process.env.NS2_CONSOLE || '').trim();
  let fromFile = '';
  try { fromFile = fs.readFileSync(HOST_FILE, 'utf8').split(/\r?\n/)[0].trim(); } catch {}
  if (!fromEnv && !fromFile)
    throw Error('No Switch 2 IP address. Use --host <ip>, NS2_CONSOLE, or tools/console-host.txt');
  return consoleHost();
}

function saveConsoleHost(host) {
  return writeConsoleHost(host);
}

// Preserves exact line numbers and 100% identical Lua 5.1 bytecode on the wire
// when a source file exceeds mac2jb's 0x7000 (28,672-byte) BODY_CAP.
// Also normalizes Windows CRLF (\r\n) to LF (\n) for cross-platform consistency.
function prepareWireBytes(fullPath) {
  const rawStr = fs.readFileSync(fullPath, 'utf8').replace(/\r\n/g, '\n');
  const raw = Buffer.from(rawStr, 'utf8');
  if (raw.length <= WIRE_CAP) return raw;
  let txt = rawStr.split('\n').map(l => (/^\s*--/.test(l) ? '' : l)).join('\n');
  if (Buffer.byteLength(txt) > WIRE_CAP) {
    txt = txt.split('\n').map(l => l.replace(/^\s+/, '')).join('\n');
  }
  const out = Buffer.from(txt, 'utf8');
  if (out.length > WIRE_CAP) {
    throw Error(`${path.basename(fullPath)} wire size ${out.length} exceeds ${WIRE_CAP}`);
  }
  return out;
}

function httpRequest(host, method, pathname, body, timeoutMs = 20000) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host, port: 8080, path: pathname, method,
      headers: {'content-type': 'text/plain', 'content-length': body.length},
    }, res => {
      const parts = [];
      res.on('data', p => parts.push(p));
      res.on('error', reject);
      res.on('end', () => {
        const text = Buffer.concat(parts).toString('utf8');
        if (res.statusCode !== 200) {
          return reject(Error(`${method} ${pathname}: HTTP ${res.statusCode} ${text.slice(0, 200).trim()}`));
        }
        resolve(text);
      });
    });
    req.setTimeout(timeoutMs, () => req.destroy(Error(`${method} ${pathname}: timeout after ${timeoutMs} ms`)));
    req.on('error', reject);
    req.end(body);
  });
}

function checkFiles() {
  for (const name of FILES) {
    const full = path.join(LUA_DIR, name);
    const lfLen = Buffer.byteLength(fs.readFileSync(full, 'utf8').replace(/\r\n/g, '\n'), 'utf8');
    const wire = prepareWireBytes(full);
    // The console receives the prepared wire form, not the raw source. The
    // latest upstream s2_wave.lua is slightly over 32,000 raw bytes but its
    // stripped wire form is well under the 28,600 HTTP cap.
    if (wire.length <= 0 || wire.length > UPLOAD_CAP) {
      throw Error(`${name} wire is ${wire.length} bytes (must be 1..${UPLOAD_CAP})`);
    }
    console.log(`OK  ${name.padEnd(16)} ${String(lfLen).padStart(6)} src / ${String(wire.length).padStart(6)} wire bytes`);
  }
}

const USAGE = `usage: node console-only/upload.cjs [options]

  --host <address>   upload to this Switch 2 address (saved to tools/console-host.txt)
  --ip <address>     alias for --host
  --check            verify the Lua files without uploading
  -h, --help         show this text

Without --host/--ip, the address comes from NS2_CONSOLE or
tools/console-host.txt. Press Y at the Seedsow launcher first so its HTTP
server is running on port 8080.`;

async function main() {
  const argv = process.argv.slice(2);
  let check = false;
  let hostArg = null;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '-h' || arg === '--help') {
      console.log(USAGE);
      return;
    } else if (arg === '--check') {
      check = true;
    } else if (arg === '--host' || arg === '--ip') {
      const value = argv[++i];
      if (!value) throw Error(arg + ' needs an address');
      hostArg = value;
    } else {
      throw Error('unknown argument: ' + arg + ' (use --help)');
    }
  }
  if (hostArg) process.env.NS2_CONSOLE = saveConsoleHost(hostArg);
  const source = await sync();
  console.log('Console-only source: ' + (source.commit ? source.commit.slice(0, 8) : 'cached') +
    (source.stale ? ' (using cached files)' : ''));
  checkFiles();
  if (check) {
    console.log('All files verified under the prepared wire (28,600) cap.');
    return;
  }
  const host = resolveConsoleHost();
  console.log(`Target Switch 2 HTTP server: http://${host}:8080`);
  for (const name of FILES) {
    const full = path.join(LUA_DIR, name);
    const wire = prepareWireBytes(full);
    process.stdout.write(`Uploading ${name} (${wire.length} B) -> save:/${name} ... `);
    const res = await httpRequest(host, 'PUT', '/save?path=' + encodeURIComponent(name), wire);
    console.log(res.trim() || 'OK');
  }
  // Populate the stock alula/older-save A aliases and the sidecar update
  // slots, exactly as the reference uploader does. Button A runs
  // exploita2.lua -> s2_main.lua; the PC flow still uses Y.
  for (const [srcName, dstName] of [
    ['exploita2.lua', 'exploita.lua'],
    ['exploita2.lua', 'exploit1.lua'],
    ['exploita2.lua', 'ax_exploita2.lua'],
    ['inject2.lua', 'ax_inject2.lua'],
  ]) {
    const wire = prepareWireBytes(path.join(LUA_DIR, srcName));
    process.stdout.write(`Uploading ${srcName} (${wire.length} B) -> save:/${dstName} ... `);
    const res = await httpRequest(host, 'PUT', '/save?path=' + encodeURIComponent(dstName), wire);
    console.log(res.trim() || 'OK');
  }
  for (const staleCore of ['core2.lua', 'ax_core2.lua']) {
    try {
      await httpRequest(host, 'DELETE', '/delete?path=' + staleCore, Buffer.alloc(0));
    } catch { /* ignore if already absent */ }
  }
  // Clean any leftover /hole scratch tree, patch ssNNN.asb fast-path on Seedsow Lua Editor saves,
  // and commit save:/ to NAND
  process.stdout.write('Cleaning any leftover /hole & committing save:/ to NAND ... ');
  const commitLua = Buffer.from([
    'package.path = "save:/?.lua;save:/lib/?.lua"',
    'local N = _G.n2h',
    'local patched_asb = "none"',
    'pcall(function()',
    '  local P = require("s2_prim")',
    '  local FS = require("s2_fs")',
    '  local rt = P.bind_n2h(N)',
    '  local fs = FS.bind_fs(rt)',
    '  local sm = fs.open_mount("save")',
    '  if sm and sm.handle ~= 0 then',
    '    local he = fs.ipc_get_entry_type(sm.handle, "/hole")',
    '    if he.transport == 0 and he.result == 0 then',
    '      fs.remove_scratch_tree(sm.handle, "/hole")',
    '    end',
    '    local dbuf, draw = rt.alloc_page(0x10000, false)',
    '    local wpkt, wpkt_raw = rt.alloc_page(0x2000, false)',
    '    local fast_block = table.concat({',
    '      "    if not engine:isDown(114) and engine:isFileExists(\\"save:/ax_inject2.lua\\") then",',
    '      "        if debug and debug.sethook then debug.sethook() end",',
    '      "        for _,id in ipairs({\\"zzlogn\\",\\"zzamask\\",\\"startmask\\",\\"500\\",\\"600\\",\\"2\\",\\"zzzzsseditor\\",\\"zzzzssprogram\\"}) do engine:tag{\\"lydel\\",id=id} end",',
    '      "        engine:tag{\\"lyc\\",id=\\"zzzzssprogram.0\\",width=\\"1280\\",height=\\"720\\",color=\\"0xff000000\\"}",',
    '      "        engine:tag{\\"lyprop\\",id=\\"zzzzssprogram\\",left=\\"0\\",top=\\"0\\",visible=\\"1\\",alpha=\\"255\\"}",',
    '      "        for _,t in ipairs({\\"autosave\\",\\"skip\\",\\"automode\\"}) do engine:tag{t,allow=\\"0\\"} end",',
    '      "        _G.seedsow_editor_key=function() end",',
    '      "        _G.seedsow_editor_event=function(_e,n) if n==\\"setonpush\\" then return 1 end return 0 end",',
    '      "        pcall(function() engine:setEventFilter(_G.seedsow_editor_event) end)",',
    '      "        local seen={}",',
    '      "        for _,k in ipairs({13,27,37,38,39,40,112,113,114,116,117,256,257,258,259,260,261,304,305,306,307}) do seen[k]=true; engine:tag{\\"delonpush\\",key=tostring(k)} end",',
    '      "        if csv and csv.advkey and csv.advkey.def then for k in pairs(csv.advkey.def) do local nk=tonumber(k) or k; if not seen[nk] then seen[nk]=true; engine:tag{\\"delonpush\\",key=tostring(nk)} end end end",',
    '      "        for role=0,14 do engine:tag{\\"keyconfig\\",role=tostring(role),keys=\\"\\"} end",',
    '      "        engine:tag{\\"flip\\"}",',
    '      "        _G.e=engine; _G.n2h_was_recovery=false",',
    '      "        _G.s2_sidecar_boot=function()",',
    '      "            if debug and debug.sethook then debug.sethook() end",',
    '      "            _G.e=engine",',
    '      "            engine:setEventHandler{onEnterFrame=\\"\\"}",',
    '      "            engine:include(\\"save:/ax_inject2.lua\\")",',
    '      "            engine:tag{\\"flip\\"}",',
    '      "        end",',
    '      "        engine:setEventHandler{onEnterFrame=\\"s2_sidecar_boot\\",onSave=\\"\\",onLoad=\\"\\",onClickWaitIn=\\"\\",onClickWaitOut=\\"\\",onDebugSkipOut=\\"\\"}",',
    '      "        return",',
    '      "    end\\n",',
    '    }, "\\n")',
    '    local patched_list = {}',
    '    for slot = 4, 120 do',
    '      local ax_path = string.format("/ax_slot%03d.lua", slot)',
    '      local ae = fs.ipc_get_entry_type(sm.handle, ax_path)',
    '      if ae.transport == 0 and ae.result == 0 then',
    '        local asb_path = string.format("/ss%03d.asb", slot)',
    '        local fh = fs.ipc_open_file(sm.handle, asb_path, 1, 0x301)',
    '        if fh ~= 0 then',
    '          local fsz = fs.ipc_file_get_size(fh)',
    '          local raw = nil',
    '          if fsz and fsz > 48 and fsz < 0x8000 then',
    '            local rpkt = P.packet(0, P.u64s(0) .. P.u64s(0) .. P.u64s(fsz), {b = {{addr = dbuf, size = fsz, mode = 1}}})',
    '            local rrep = fs.send_packet(fh, rpkt, wpkt)',
    '            if rrep.transport == 0 and rrep.result == 0 then raw = rt.rd(dbuf, fsz) end',
    '          end',
    '          rt.close_handle(fh)',
    '          if raw and raw:sub(1, 8) == "ASB\\0\\0\\4\\0\\0" then',
    '            local slen = P.u32(raw, 40)',
    '            if (44 + slen) < #raw and raw:byte(44 + slen + 1) == 0 then',
    '              local script = raw:sub(45, 44 + slen)',
    '              local nl = script:find("\\n", 1, true)',
    '              local base_pos = script:find("    local base=engine:var(", 1, true)',
    '              if nl and base_pos and base_pos > nl then',
    '                local new_script = script:sub(1, nl) .. fast_block .. script:sub(base_pos)',
    '                if new_script == script then',
    '                  patched_list[#patched_list + 1] = asb_path .. "(already)"',
    '                else',
    '                  local new_raw = raw:sub(1, 40) .. P.u32s(#new_script) .. new_script .. raw:sub(45 + slen)',
    '                  fs.ipc_delete_file(sm.handle, asb_path)',
    '                  fs.ipc_commit(sm.handle)',
    '                  if fs.ipc_create_file(sm.handle, asb_path, #new_raw) == 0 then',
    '                    local wfh = fs.ipc_open_file(sm.handle, asb_path, 3, 0x301)',
    '                    if wfh ~= 0 then',
    '                      rt.wr(dbuf, new_raw)',
    '                      local w_pkt = P.packet(1, P.u32s(1) .. P.u32s(0) .. P.u64s(0) .. P.u64s(#new_raw), {a = {{addr = dbuf, size = #new_raw, mode = 1}}})',
    '                      local wrep = fs.send_packet(wfh, w_pkt, wpkt)',
    '                      rt.memset(dbuf, 0, #new_raw + 16)',
    '                      local v_pkt = P.packet(0, P.u64s(0) .. P.u64s(0) .. P.u64s(#new_raw), {b = {{addr = dbuf, size = #new_raw, mode = 1}}})',
    '                      local vrep = fs.send_packet(wfh, v_pkt, wpkt)',
    '                      local vraw = (vrep.transport == 0 and vrep.result == 0) and rt.rd(dbuf, #new_raw) or nil',
    '                      rt.close_handle(wfh)',
    '                      fs.ipc_commit(sm.handle)',
    '                      if wrep.transport == 0 and wrep.result == 0 and vraw == new_raw then',
    '                        patched_list[#patched_list + 1] = asb_path',
    '                      end',
    '                    end',
    '                  end',
    '                end',
    '              end',
    '            end',
    '          end',
    '        end',
    '      end',
    '    end',
    '    if #patched_list > 0 then patched_asb = table.concat(patched_list, ",") end',
    '    rt.free_raw(wpkt_raw)',
    '    rt.free_raw(draw)',
    '    rt.close_handle(sm.handle)',
    '  end',
    'end)',
    'local s = "save\\0"',
    'local p = N.str_addr(s) + 0x18',
    'local fn = (N.offsets_sdk and N.offsets_sdk.fs_commit_save_data) and N.sdk("fs_commit_save_data") or (N.sdk_base + 0x0a7f70)',
    'local r = N.call_deep(fn, p, 0, 0, 0, 0)',
    'if N.log then N.log(string.format("[+] UPLOAD COMPLETE: files committed, /hole cleaned, asb=%s (commit_rc=0x%x)", patched_asb, r or -1)) end',
    'print(string.format("commit_rc=0x%x asb=%s", r or -1, patched_asb))',
  ].join('\n'), 'utf8');
  const commitRes = await httpRequest(host, 'POST', '/eval', commitLua);
  console.log(commitRes.replace(/\s+/g, ' ').trim());
  console.log('Upload complete.');
}

main().catch(err => {
  console.error('ERROR:', err.message);
  process.exit(1);
});
