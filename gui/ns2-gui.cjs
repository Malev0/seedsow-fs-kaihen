#!/usr/bin/env node
'use strict';
// Seedsow Lullaby — SD card setup & save upload GUI.
//
// A small local HTTP server for the single page in ns2-gui.html:
//   GET  /                     the page
//   GET  /api/state            console host/status, kaiHEN release, busy flag, progress
//   GET  /api/log?since=N      log lines from index N
//   POST /api/console-host     {host}: save the console address and probe it
//   POST /api/upload           upload the Lua save (tools/upload-semi-untethered.cjs)
//   POST /api/kaihen/download  download the latest kaiHEN release into <repo>/kaihen
//   POST /api/kaihen/local     install a local release ZIP (raw body) or folder ({path})
//   GET  /api/kaihen/status    installed + latest kaiHEN release
//   POST /api/prepare-sd       {target?}: copy the kaiHEN release onto the SD card
//                              (native folder picker when no target is given)
//   POST /api/quit             stop the GUI
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawn} = require('node:child_process');

const ROOT = path.resolve(__dirname, '..');
const TOOLS = path.join(ROOT, 'tools');
const PAGE = path.join(__dirname, 'ns2-gui.html');
const PORT = Number(process.env.NS2_GUI_PORT || 31338);

const {consoleHost, writeConsoleHost} = require(path.join(TOOLS, 'console-host.cjs'));
const KAIHEN_RELEASE = require(path.join(TOOLS, 'kaihen-release.cjs'));

const MAX_LINES = 4000;
const lines = [];
const state = {
  consoleHost: consoleHost(),
  busy: null,        // null | 'upload' | 'kaihen' | 'sd'
  progress: null,    // {phase, percent, received, total}
  kaihen: null,      // {ok, upToDate, local, latest}
  sd: null,          // {target, ok}
};

function addLine(text) {
  for (const part of String(text).split(/\r?\n/)) {
    if (part.length === 0) continue;
    lines.push(part);
  }
  if (lines.length > MAX_LINES) lines.splice(0, lines.length - MAX_LINES);
}

function send(res, code, body, type = 'application/json') {
  const text = typeof body === 'string' ? body : JSON.stringify(body);
  res.writeHead(code, {'content-type': type + '; charset=utf-8', 'cache-control': 'no-store'});
  res.end(text);
}

function readBody(req, limit = 64 * 1024 * 1024) {
  return new Promise((resolve, reject) => {
    const parts = [];
    let total = 0;
    req.on('data', chunk => {
      total += chunk.length;
      if (total > limit) {
        reject(Error('request body too large'));
        req.destroy();
        return;
      }
      parts.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(parts)));
    req.on('error', reject);
  });
}

function runStream(file, args, options = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, {
      cwd: ROOT,
      env: {...process.env, ...(options.env || {})},
      windowsHide: options.windowsHide !== false,
    });
    let buffer = '';
    const onData = chunk => {
      buffer += chunk.toString('utf8');
      const parts = buffer.split(/\r?\n/);
      buffer = parts.pop();
      for (const part of parts) addLine(part);
    };
    child.stdout.on('data', onData);
    child.stderr.on('data', onData);
    child.on('error', reject);
    child.on('close', code => {
      if (buffer.trim()) addLine(buffer.trim());
      resolve(code == null ? 1 : code);
    });
  });
}

async function refreshKaihen() {
  try {
    state.kaihen = await KAIHEN_RELEASE.status();
  } catch (error) {
    state.kaihen = {ok: false, error: error.message, local: KAIHEN_RELEASE.localRelease()};
  }
  return state.kaihen;
}

async function handle(req, res) {
  const url = new URL(req.url, 'http://127.0.0.1');
  const pathname = url.pathname;

  if (req.method === 'GET' && (pathname === '/' || pathname === '/index.html')) {
    return send(res, 200, fs.readFileSync(PAGE, 'utf8'), 'text/html');
  }
  if (req.method === 'GET' && pathname === '/api/state') {
    return send(res, 200, {
      consoleHost: state.consoleHost,
      busy: state.busy,
      progress: state.progress,
      kaihen: state.kaihen,
      sd: state.sd,
      lineCount: lines.length,
    });
  }
  if (req.method === 'GET' && pathname === '/api/log') {
    const since = Math.max(0, Number(url.searchParams.get('since')) || 0);
    return send(res, 200, {lines: lines.slice(since), next: lines.length});
  }
  if (req.method === 'GET' && pathname === '/api/kaihen/status') {
    return send(res, 200, await refreshKaihen());
  }
  if (req.method === 'POST' && pathname === '/api/console-host') {
    let body = {};
    try { body = JSON.parse((await readBody(req, 8192)) || '{}'); } catch {}
    const host = String(body.host || '').trim();
    if (!/^[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$/.test(host))
      return send(res, 400, {ok: false, error: 'that is not a valid IPv4 address or host name'});
    try {
      writeConsoleHost(host);
      state.consoleHost = host;
      addLine(`[gui] console address set to ${host}`);
      return send(res, 200, {ok: true, host});
    } catch (error) {
      return send(res, 500, {ok: false, error: error.message});
    }
  }
  if (req.method === 'POST' && pathname === '/api/upload') {
    if (state.busy) return send(res, 409, {ok: false, error: 'busy: ' + state.busy});
    state.busy = 'upload';
    addLine('[gui] uploading the save (press Y at the Seedsow launcher first) ...');
    try {
      const code = await runStream(process.execPath,
        [path.join(TOOLS, 'upload-semi-untethered.cjs'), '--host', state.consoleHost]);
      addLine(code === 0 ? '[gui] upload finished' : `[gui] upload failed (exit ${code})`);
      return send(res, code === 0 ? 200 : 500, {ok: code === 0, code});
    } catch (error) {
      addLine('[gui] upload failed: ' + error.message);
      return send(res, 500, {ok: false, error: error.message});
    } finally {
      state.busy = null;
    }
  }
  if (req.method === 'POST' && pathname === '/api/kaihen/download') {
    if (state.busy) return send(res, 409, {ok: false, error: 'busy: ' + state.busy});
    state.busy = 'kaihen';
    state.progress = {phase: 'starting', percent: 0};
    addLine('[gui] downloading the latest kaiHEN release ...');
    try {
      const result = await KAIHEN_RELEASE.updateFromLatest({
        onProgress: p => { state.progress = p; },
      });
      addLine(`[gui] installed kaiHEN ${result.tag} (${result.count} files)`);
      await refreshKaihen();
      return send(res, 200, {ok: true, tag: result.tag, count: result.count});
    } catch (error) {
      addLine('[gui] kaiHEN download failed: ' + error.message);
      return send(res, 500, {ok: false, error: error.message});
    } finally {
      state.busy = null;
      state.progress = null;
    }
  }
  if (req.method === 'POST' && pathname === '/api/kaihen/local') {
    if (state.busy) return send(res, 409, {ok: false, error: 'busy: ' + state.busy});
    const type = String(req.headers['content-type'] || '');
    let source = null;
    let temp = null;
    try {
      if (type.startsWith('application/json')) {
        let body = {};
        try { body = JSON.parse((await readBody(req, 8192)) || '{}'); } catch {}
        source = String(body.path || '').trim();
        if (!source) return send(res, 400, {ok: false, error: 'no path given'});
        if (!fs.existsSync(source)) return send(res, 400, {ok: false, error: 'not found: ' + source});
      } else {
        const bytes = await readBody(req);
        if (!bytes.length) return send(res, 400, {ok: false, error: 'empty upload'});
        const name = path.basename(String(url.searchParams.get('name') || 'kaihen-local.zip'));
        temp = path.join(os.tmpdir(), `kaihen-local-${Date.now()}-${name}`);
        fs.writeFileSync(temp, bytes);
        source = temp;
        const tag = KAIHEN_RELEASE.tagFromName(name);
        state.busy = 'kaihen';
        addLine('[gui] installing local kaiHEN release ' + name + ' ...');
        const result = KAIHEN_RELEASE.installFromZip(source, {name, tag});
        addLine(`[gui] installed kaiHEN ${result.tag || '(local)'} (${result.count} files)`);
        await refreshKaihen();
        return send(res, 200, {ok: true, tag: result.tag, count: result.count});
      }
      state.busy = 'kaihen';
      addLine('[gui] installing local kaiHEN release ' + path.basename(source) + ' ...');
      const result = fs.statSync(source).isDirectory()
        ? KAIHEN_RELEASE.installFromFolder(source)
        : KAIHEN_RELEASE.installFromZip(source);
      addLine(`[gui] installed kaiHEN ${result.tag || '(local)'} (${result.count} files)`);
      await refreshKaihen();
      return send(res, 200, {ok: true, tag: result.tag, count: result.count});
    } catch (error) {
      addLine('[gui] local kaiHEN install failed: ' + error.message);
      return send(res, 500, {ok: false, error: error.message});
    } finally {
      if (temp) { try { fs.rmSync(temp, {force: true}); } catch {} }
      state.busy = null;
    }
  }
  if (req.method === 'POST' && pathname === '/api/prepare-sd') {
    if (state.busy) return send(res, 409, {ok: false, error: 'busy: ' + state.busy});
    let body = {};
    try { body = JSON.parse((await readBody(req, 8192)) || '{}'); } catch {}
    const target = String(body.target || '').trim();
    state.busy = 'sd';
    addLine(target
      ? `[gui] preparing the SD card at ${target} ...`
      : '[gui] preparing the SD card: choose the SD card root in the folder dialog ...');
    try {
      const args = [path.join(TOOLS, 'prepare-sd.cjs')];
      if (target) args.push('--target', target);
      const code = await runStream(process.execPath, args, {windowsHide: false});
      state.sd = {target: target || null, ok: code === 0};
      addLine(code === 0 ? '[gui] SD card prepared' : `[gui] SD card setup failed (exit ${code})`);
      return send(res, code === 0 ? 200 : 500, {ok: code === 0, code});
    } catch (error) {
      addLine('[gui] SD card setup failed: ' + error.message);
      return send(res, 500, {ok: false, error: error.message});
    } finally {
      state.busy = null;
    }
  }
  if (req.method === 'POST' && pathname === '/api/quit') {
    send(res, 200, {ok: true});
    setTimeout(() => process.exit(0), 100);
    return;
  }
  return send(res, 404, {error: 'not found'});
}

const server = http.createServer((req, res) => {
  handle(req, res).catch(error => {
    addLine('[gui] error: ' + error.message);
    try { send(res, 500, {ok: false, error: error.message}); } catch {}
  });
});

server.listen(PORT, '127.0.0.1', () => {
  addLine(`[gui] listening on http://127.0.0.1:${PORT}`);
  refreshKaihen().catch(() => {});
});
