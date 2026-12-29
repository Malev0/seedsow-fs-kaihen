#!/usr/bin/env node
'use strict';
// Prepare an SD card for the console-only (semi-untethered) chain.
//
// Uses the kaiHEN release cached in <repo>/kaihen (downloading the latest one
// from GitHub when it is missing, or installing the release given with --from),
// asks for the SD card root with the native folder picker, and copies the
// release onto the card:
//
//   <SD>/hbmenu.nro
//   <SD>/kaihen/bin/bootstrap.bin        (the release's bootstrap.bin)
//   <SD>/kaihen/bin/ro/main
//   <SD>/kaihen/bin/hen/main
//   <SD>/kaihen/bin/game/main
//   <SD>/kaihen/bin/attach/subsdk        (kaiHEN 1.0.0+)
//   <SD>/kaihen/lib/*.so*
//   <SD>/kaihen/system.json
//   <SD>/kaihen/licenses/...
//   <SD>/switch/...
//
// kaiHEN releases ship an sdcard/ folder that mirrors the card; the release's
// top-level bootstrap.bin is placed in kaihen/bin (where the exploit looks for
// it first). Older flat releases are copied to the same layout.
//
// Usage:
//   node tools/prepare-sd.cjs                    (native folder picker)
//   node tools/prepare-sd.cjs --target E:\       (no picker; useful for tests)
//   node tools/prepare-sd.cjs --from <zip|dir>   (install a local release first)

const fs = require('node:fs');
const path = require('node:path');
const {execFileSync} = require('node:child_process');
const {hasRelease, updateFromLatest, installFromZip, installFromFolder} = require('./kaihen-release.cjs');

const ROOT = path.resolve(__dirname, '..');
const KAIHEN = path.join(ROOT, 'kaihen');

function log(message) { console.log(message); }

function pickFolder() {
  if (process.platform === 'win32') {
    const script = [
      'Add-Type -AssemblyName System.Windows.Forms',
      '$owner = New-Object System.Windows.Forms.Form',
      '$owner.TopMost = $true',
      '$owner.ShowInTaskbar = $false',
      "$owner.FormBorderStyle = 'None'",
      '$owner.Width = 1; $owner.Height = 1',
      "$owner.StartPosition = 'CenterScreen'",
      '$owner.Opacity = 0.01',
      '$owner.Show()',
      '$d = New-Object System.Windows.Forms.FolderBrowserDialog',
      "$d.Description = 'Select the SD card root (the folder containing Nintendo/switch)'",
      "$d.ShowNewFolderButton = $false",
      "if ($d.ShowDialog($owner) -eq 'OK') { [Console]::Out.Write($d.SelectedPath) }",
      '$owner.Close()',
    ].join('; ');
    const out = execFileSync('powershell',
      ['-NoProfile', '-STA', '-WindowStyle', 'Normal', '-Command', script],
      {encoding: 'utf8', windowsHide: false});
    return out.trim();
  }
  if (process.platform === 'darwin') {
    const out = execFileSync('osascript',
      ['-e', 'POSIX path of (choose folder with prompt "Select the SD card root")'],
      {encoding: 'utf8'});
    return out.trim();
  }
  for (const [command, args] of [
    ['zenity', ['--file-selection', '--directory', '--title=Select the SD card root']],
    ['kdialog', ['--getexistingdirectory', '.', '--title', 'Select the SD card root']],
  ]) {
    try {
      const out = execFileSync(command, args, {encoding: 'utf8'});
      if (out.trim()) return out.trim();
    } catch { /* try the next picker */ }
  }
  throw Error('no folder picker available; pass --target <SD root>');
}

function copyFile(source, target) {
  if (!fs.existsSync(source)) return false;
  const parent = path.dirname(target);
  if (!fs.existsSync(parent)) fs.mkdirSync(parent, {recursive: true});
  fs.copyFileSync(source, target);
  log('  ' + target);
  return true;
}

function copyTree(source, target) {
  if (!fs.existsSync(source)) return;
  if (!fs.existsSync(target)) fs.mkdirSync(target, {recursive: true});
  for (const entry of fs.readdirSync(source, {withFileTypes: true})) {
    if (entry.name.startsWith('.')) continue;
    const from = path.join(source, entry.name);
    const to = path.join(target, entry.name);
    if (entry.isDirectory()) copyTree(from, to);
    else if (entry.isFile()) copyFile(from, to);
  }
}

function copyRelease(target) {
  log('Copying kaiHEN to ' + target + ' ...');
  const sdcard = path.join(KAIHEN, 'sdcard');
  if (fs.existsSync(sdcard)) {
    // kaiHEN 20261123+ ships sdcard/ already laid out as the card.
    copyTree(sdcard, target);
    // 20261128 moved OunceShell into switch/ounceshell/ounceshell.nro.
    const oldProgram = path.join(target, 'switch', 'ounceshell.nro');
    if (fs.existsSync(oldProgram)) {
      fs.rmSync(oldProgram, {force: true});
      log('  removed ' + oldProgram);
    }
    // The release's top-level bootstrap.bin goes to kaihen/bin, where the
    // exploit looks for it first.
    if (!copyFile(path.join(KAIHEN, 'bootstrap.bin'), path.join(target, 'kaihen', 'bin', 'bootstrap.bin')))
      throw Error('the kaiHEN release has no bootstrap.bin');
    copyFile(path.join(KAIHEN, 'ro', 'main'), path.join(target, 'kaihen', 'bin', 'ro', 'main'));
    copyTree(path.join(KAIHEN, 'licenses'), path.join(target, 'kaihen', 'licenses'));
  } else {
    // Older flat release: mirror the local kaihen folder, then place the
    // documented SD layout too. Remove the new-layout shared libraries and
    // sdcard mirror so the card does not keep stale files.
    for (const stale of ['lib', 'sdcard']) {
      const pathName = path.join(target, 'kaihen', stale);
      if (!fs.existsSync(pathName)) continue;
      fs.rmSync(pathName, {recursive: true, force: true});
      log('  removed ' + pathName);
    }
    copyTree(KAIHEN, path.join(target, 'kaihen'));
    copyFile(path.join(KAIHEN, 'hbmenu.nro'), path.join(target, 'hbmenu.nro'));
    for (const relative of ['bootstrap.bin', 'ro/main', 'hen/main', 'game/main'])
      copyFile(path.join(KAIHEN, relative), path.join(target, 'kaihen', 'bin', relative));

    const programs = path.join(KAIHEN, 'programs');
    if (fs.existsSync(programs)) {
      for (const entry of fs.readdirSync(programs, {withFileTypes: true})) {
        if (!entry.isFile() || !entry.name.toLowerCase().endsWith('.nro')) continue;
        copyFile(path.join(programs, entry.name), path.join(target, 'switch', entry.name));
      }
    }
  }

  const required = [
    'kaihen/bin/bootstrap.bin',
    'kaihen/bin/ro/main',
    'kaihen/bin/hen/main',
    'kaihen/bin/game/main',
  ];
  const missing = required.filter(rel => !fs.existsSync(path.join(target, rel)));
  if (missing.length) throw Error('SD card is missing ' + missing.join(', '));
  log('Verified: ' + required.join(', '));
}

async function main() {
  const argv = process.argv.slice(2);
  let target = null;
  let from = null;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--target') {
      target = argv[++i];
      if (!target) throw Error('--target needs a folder');
    } else if (argv[i] === '--from') {
      from = argv[++i];
      if (!from) throw Error('--from needs a zip file or a release folder');
    } else if (argv[i] === '-h' || argv[i] === '--help') {
      console.log('usage: node tools/prepare-sd.cjs [--target <SD root>] [--from <zip|folder>]');
      return;
    } else throw Error('unknown argument: ' + argv[i]);
  }

  if (from) {
    const source = path.resolve(from);
    if (!fs.existsSync(source)) throw Error('not found: ' + source);
    const result = fs.statSync(source).isDirectory()
      ? installFromFolder(source)
      : installFromZip(source);
    log('Installed kaiHEN ' + (result.tag || '(local)') + ' (' + result.count + ' files).');
  } else if (!hasRelease(KAIHEN)) {
    log('kaiHEN is not downloaded; downloading the latest release ...');
    const result = await updateFromLatest();
    log('Downloaded kaiHEN ' + result.tag + ' (' + result.count + ' files).');
  } else {
    const local = require('./kaihen-release.cjs').localRelease();
    log('Using the kaiHEN release in ' + KAIHEN + (local.tag ? ' (' + local.tag + ')' : ''));
  }

  const picked = target || pickFolder();
  if (!picked) throw Error('no folder selected');
  target = path.resolve(picked);
  if (!fs.existsSync(target) || !fs.statSync(target).isDirectory())
    throw Error('SD card folder not found: ' + target);

  copyRelease(target);
  log('SD card prepared at ' + target);
}

main().catch(error => {
  console.error('ERROR: ' + error.message);
  process.exitCode = 1;
});
