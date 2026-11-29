'use strict';
// Fetch the console-only Lua modules straight from the rushinz GitLab repo.
//
// The kit does not ship these files. On each upload the latest main commit is
// compared with the cached commit in lua/source.json; a different commit
// downloads all 14 modules again. If GitLab is unreachable, the cached copy is
// used.
const fs = require('node:fs');
const path = require('node:path');
const {getJson, getText} = require('../tools/zip.cjs');

const PROJECT = 'rushinz%2Fseedsow-semi-untethered';
const COMMITS = `https://gitlab.com/api/v4/projects/${PROJECT}/repository/commits?per_page=1&ref_name=main`;
const RAW = (sha, file) =>
  `https://gitlab.com/api/v4/projects/${PROJECT}/repository/files/lua%2F${encodeURIComponent(file)}/raw?ref=${sha}`;

const LUA_DIR = path.join(__dirname, 'lua');
const MARKER = path.join(LUA_DIR, 'source.json');

const FILES = [
  's2_rt.lua',
  's2_prim.lua',
  's2_fshlp.lua',
  's2_fs.lua',
  's2_wave.lua',
  's2_race.lua',
  's2_scan.lua',
  's2_promote.lua',
  's2_kh_ro.lua',
  's2_kaihen.lua',
  's2_main.lua',
  'core2.lua',
  'exploita2.lua',
  'inject2.lua',
];

function log(message) { console.log('[source] ' + message); }

function readMarker() {
  try { return JSON.parse(fs.readFileSync(MARKER, 'utf8')); } catch { return null; }
}

function hasFiles(dir = LUA_DIR) {
  return FILES.every(file => {
    try {
      const stat = fs.statSync(path.join(dir, file));
      return stat.isFile() && stat.size > 0;
    } catch { return false; }
  });
}

async function latestCommit() {
  const rows = await getJson(COMMITS);
  const row = Array.isArray(rows) ? rows[0] : null;
  if (!row?.id) throw Error('GitLab returned no commit for ' + PROJECT);
  return {commit: row.id, date: row.committed_date || row.created_at || null,
    title: row.title || ''};
}

async function sync({force = false} = {}) {
  let latest;
  try {
    latest = await latestCommit();
  } catch (error) {
    if (hasFiles()) {
      const cached = readMarker();
      log('check failed (' + error.message + '); using cached ' + (cached?.commit || 'files'));
      return {commit: cached?.commit || null, cached: true, stale: true};
    }
    throw error;
  }

  const local = readMarker();
  if (!force && local?.commit === latest.commit && hasFiles()) {
    log('up to date at ' + latest.commit.slice(0, 8) + (latest.date ? ' (' + latest.date + ')' : ''));
    return {...latest, cached: true, stale: false};
  }

  log('downloading ' + latest.commit.slice(0, 8) + (latest.date ? ' (' + latest.date + ')' : ''));
  const temp = LUA_DIR + '.next';
  fs.rmSync(temp, {recursive: true, force: true});
  fs.mkdirSync(temp, {recursive: true});
  try {
    for (const file of FILES) {
      const text = await getText(RAW(latest.commit, file));
      if (!text || !text.length) throw Error('empty file from GitLab: ' + file);
      fs.writeFileSync(path.join(temp, file), text);
      log('  ' + file.padEnd(16) + ' ' + Buffer.byteLength(text) + ' bytes');
    }
    fs.writeFileSync(path.join(temp, 'source.json'),
      JSON.stringify({...latest, downloadedAt: new Date().toISOString()}, null, 2) + '\n');
    fs.rmSync(LUA_DIR, {recursive: true, force: true});
    fs.renameSync(temp, LUA_DIR);
  } catch (error) {
    fs.rmSync(temp, {recursive: true, force: true});
    if (hasFiles()) {
      log('download failed (' + error.message + '); using cached files');
      return {commit: local?.commit || null, cached: true, stale: true};
    }
    throw error;
  }
  return {...latest, cached: false, stale: false};
}

module.exports = {FILES, LUA_DIR, MARKER, latestCommit, readMarker, sync, hasFiles};

if (require.main === module) {
  sync({force: process.argv.includes('--force')})
    .then(result => console.log(JSON.stringify(result, null, 2)))
    .catch(error => { console.error(error.message); process.exitCode = 1; });
}
