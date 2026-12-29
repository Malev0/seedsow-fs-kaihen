'use strict';
// Download the latest kaiHEN release ZIP, extract it, copy the release into
// <repo>/kaihen, and remove the temporary ZIP. Also installs a local release
// ZIP or folder (the GUI's "Use local kaiHEN release" and prepare-sd --from).
//
// kaiHEN releases ship bootstrap.bin plus an sdcard/ folder that mirrors the
// card; older releases use the flat layout (hbmenu.nro, ro/main, hen/main,
// game/main, programs/, licenses/). A release may wrap either layout in one
// top-level folder; findReleaseRoot() handles both. The installed release is
// recorded in <repo>/kaihen/release.json.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {download, getJson, extract} = require('./zip.cjs');
const {update, isRelease} = require('./update-kaihen.cjs');

const OWNER = 'ouncebrew';
const REPO = 'kaihen';
const API = `https://api.github.com/repos/${OWNER}/${REPO}/releases/latest`;
const FALLBACK = {
  tag: '1.0.0',
  name: 'kaiHEN 1.0.0',
  publishedAt: '2026-12-29T00:00:00Z',
  htmlUrl: 'https://github.com/ouncebrew/kaihen/releases/tag/1.0.0',
  asset: {
    name: 'kaihen_1_0_0.zip',
    url: 'https://github.com/ouncebrew/kaihen/releases/download/1.0.0/kaihen_1_0_0.zip',
    size: 21482550,
  },
};
const KAIHEN = path.join(__dirname, '..', 'kaihen');
const MARKER = path.join(KAIHEN, 'release.json');

function tagDay(tag) {
  const match = String(tag || '').match(/^(\d{8})/);
  return match ? Number(match[1]) : 0;
}

function versionParts(tag) {
  const text = String(tag || '');
  if (!/^\d+(?:\.\d+)*$/.test(text)) return null;
  return text.split('.').map(Number);
}

// A local release from the same day or later is acceptable; a version tag
// (1.0.0) compares numerically against another version tag.
function localAtLeast(localTag, latestTag) {
  if (!localTag || !latestTag) return false;
  if (localTag === latestTag) return true;
  const a = versionParts(localTag);
  const b = versionParts(latestTag);
  if (a && b) {
    for (let i = 0; i < Math.max(a.length, b.length); i++) {
      const x = a[i] || 0, y = b[i] || 0;
      if (x !== y) return x > y;
    }
    return true;
  }
  const localDay = tagDay(localTag);
  const latestDay = tagDay(latestTag);
  return Boolean(localDay && latestDay && localDay >= latestDay);
}

// The release tag from a release file name: kaihen_1_0_0.zip -> 1.0.0,
// kaiHEN-20261128.1.zip -> 20261128.1.
function tagFromName(name) {
  const text = String(name || '');
  let match = text.match(/kaihen[_-](\d+)_(\d+)_(\d+)/i);
  if (match) return `${Number(match[1])}.${Number(match[2])}.${Number(match[3])}`;
  match = text.match(/kaihen[-_](\d{8}(?:\.\d+)?)/i);
  if (match) return match[1];
  return null;
}

function hasRelease(dir) {
  try { return isRelease(dir); } catch { return false; }
}

function findReleaseRoot(directory) {
  const queue = [directory];
  while (queue.length) {
    const dir = queue.shift();
    if (hasRelease(dir)) return dir;
    for (const entry of fs.readdirSync(dir, {withFileTypes: true})) {
      if (entry.isDirectory()) queue.push(path.join(dir, entry.name));
    }
  }
  throw Error('the kaiHEN release ZIP has no bootstrap.bin + ro/main with an sdcard/ folder or the flat layout');
}

async function latest(options = {}) {
  try {
    const release = await getJson(API, options);
    const assets = Array.isArray(release.assets) ? release.assets : [];
    const zip = assets.find(asset => /^kaiHEN-.*\.zip$/i.test(asset.name)) ||
      assets.find(asset => /\.zip$/i.test(asset.name));
    if (zip) {
      return {
        tag: release.tag_name,
        name: release.name || release.tag_name,
        publishedAt: release.published_at,
        htmlUrl: release.html_url,
        asset: {name: zip.name, url: zip.browser_download_url, size: zip.size},
      };
    }
  } catch { /* offline or rate-limited: use the last known release */ }
  return {...FALLBACK, asset: {...FALLBACK.asset}};
}

function readMarker() {
  try { return JSON.parse(fs.readFileSync(MARKER, 'utf8')); } catch { return null; }
}

// What is actually installed in kaihen/: the marker written by update().
function localRelease() {
  const valid = hasRelease(KAIHEN);
  const marker = readMarker();
  if (marker?.tag) {
    return {tag: marker.tag, valid, name: marker.name || null,
      source: 'marker', installedAt: marker.installedAt || null};
  }
  return {tag: null, valid, source: valid ? 'layout' : (marker ? 'marker-no-tag' : 'none')};
}

async function status() {
  const local = localRelease();
  try {
    const info = await latest({timeout: 10000});
    return {ok: true, upToDate: Boolean(local.valid && local.tag && localAtLeast(local.tag, info.tag)),
      local, latest: {tag: info.tag, name: info.name, htmlUrl: info.htmlUrl,
        asset: info.asset?.name || null}};
  } catch (error) {
    return {ok: false, error: error.message, upToDate: null, local};
  }
}

async function updateFromLatest(options = {}) {
  const info = await latest();
  const onProgress = typeof options.onProgress === 'function' ? options.onProgress : null;
  const total = Number(info.asset.size) || 0;
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'ns2-kaihen-'));
  try {
    const zipFile = path.join(temp, info.asset.name || 'kaiHEN.zip');
    try {
      await download(info.asset.url, zipFile, {timeout: 10 * 60 * 1000,
        totalHint: total, onProgress});
    } catch (error) {
      if (/HTTP 404/.test(error.message))
        throw Error(`kaiHEN ${info.tag} has no downloadable release asset (the GitHub release was removed). ` +
          `Use Update kaiHEN (local file) with the ${info.tag} release ZIP.`);
      throw error;
    }
    if (onProgress) onProgress({phase: 'extracting', received: total, total, percent: 100});
    const extracted = path.join(temp, 'release');
    extract(zipFile, extracted);
    if (onProgress) onProgress({phase: 'installing', received: total, total, percent: 100});
    const root = findReleaseRoot(extracted);
    const result = update(root, {tag: info.tag, name: info.name, asset: info.asset.name});
    if (onProgress) onProgress({phase: 'done', received: total, total, percent: 100});
    return {tag: info.tag, name: info.name, asset: info.asset.name,
      target: result.target, files: result.files, count: result.count};
  } finally {
    try { fs.rmSync(temp, {recursive: true, force: true}); } catch {}
  }
}

function installFromZip(zipFile, meta = {}) {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'ns2-kaihen-'));
  try {
    const extracted = path.join(temp, 'release');
    extract(zipFile, extracted);
    const root = findReleaseRoot(extracted);
    const tag = meta.tag || tagFromName(path.basename(zipFile));
    const result = update(root, {...meta, tag, name: meta.name || path.basename(zipFile)});
    return {tag: tag || null, target: result.target, files: result.files, count: result.count};
  } finally {
    try { fs.rmSync(temp, {recursive: true, force: true}); } catch {}
  }
}

function installFromFolder(folder, meta = {}) {
  const tag = meta.tag || tagFromName(path.basename(folder));
  const result = update(folder, {...meta, tag, name: meta.name || path.basename(folder)});
  return {tag: tag || null, target: result.target, files: result.files, count: result.count};
}

module.exports = {latest, updateFromLatest, installFromZip, installFromFolder,
  findReleaseRoot, hasRelease, localRelease, status, tagFromName};

if (require.main === module) {
  const mode = process.argv.includes('--status') ? 'status'
    : process.argv.includes('--check') ? 'check' : 'update';
  const run = mode === 'status' ? status : mode === 'check' ? latest : updateFromLatest;
  run().then(result => {
    console.log(JSON.stringify(result, null, 2));
  }).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
