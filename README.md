# seedsow-fs-kaihen — SD card setup & save upload GUI

A small local GUI for the two one-time steps of the on-console *Seedsow Lullaby* exploit:

1. **SD card setup** — get a kaiHEN release (downloaded from the latest GitHub release, or a
   local release ZIP) and copy it onto the SD card.
2. **Save upload** — upload the 24 Lua modules in `lua/` to the console's `save:/` through the
   launcher's HTTP server, then commit the save.

Everything else (the exploit itself) runs on the console from `save:/` — see the
`seedsow-semi-untethered` project for the Lua modules.

## Run

- **Windows:** double-click `start-gui.bat` (or `node gui/ns2-gui.cjs`).
- **Linux:** `./start-gui.sh`
- **macOS:** `./start-gui.command`

The GUI opens at <http://127.0.0.1:31338>. `stop-gui.bat` / `stop-gui.sh` stop it.

## SD card setup

The **SD card setup** panel shows the kaiHEN release cached in `kaihen/` and the latest GitHub
release (`ouncebrew/kaihen`), with two ways to install a release into the cache:

- **Download latest kaiHEN** — fetches the latest release ZIP from GitHub, extracts it and
  installs it into `kaihen/`.
- **Use local kaiHEN .zip…** — installs a release ZIP you already have (for example
  `kaihen_1_0_0.zip`).

**Prepare SD card** copies the cached release onto the SD card root (the folder containing
`Nintendo/` and `switch/`). Leave the path blank to pick the folder in a native dialog.
It writes:

```text
<SD>/
├── hbmenu.nro
├── kaihen/
│   ├── bin/
│   │   ├── bootstrap.bin        # the release's bootstrap.bin (looked up here first)
│   │   ├── ro/main
│   │   ├── hen/main
│   │   ├── game/main
│   │   ├── attach/subsdk        # kaiHEN 1.0.0+
│   │   └── creport/rtld         # kaiHEN 1.0.0 (optional crash reporter)
│   ├── lib/*.so*
│   ├── system.json
│   └── licenses/...
└── switch/...
```

The exploit looks for `bootstrap.bin` in this order: `/kaihen/bin/bootstrap.bin`,
`/kaihen/bootstrap.bin`, `/bootstrap.bin`.

The same step is available from the command line:

```sh
node tools/prepare-sd.cjs                      # folder dialog
node tools/prepare-sd.cjs --target E:\         # explicit SD root
node tools/prepare-sd.cjs --from kaihen_1_0_0.zip --target E:\   # install a local release first
```

## Save upload

Press **Y** at the Seedsow Lullaby launcher so its HTTP server (port 8080) is running, set the
console's IP in the **Console** panel, then click **Upload save to console**. The GUI runs
`tools/upload-semi-untethered.cjs --host <ip>`, which:

- strips Lua comments and checks every file against the 28,600-byte wire cap,
- uploads the 24 modules in `lua/` to `save:/`,
- invokes `nn::fs::CommitSaveData("save")` so they persist across reboots.

From the command line:

```sh
node tools/upload-semi-untethered.cjs --check                # verify wire sizes locally
node tools/upload-semi-untethered.cjs --host 192.168.1.50    # upload
```

## Repository layout

```text
gui/ns2-gui.cjs              local HTTP server (state, log, upload, kaiHEN, SD setup)
gui/ns2-gui.html             the single page
lua/                         the 24 on-console Lua 5.1 modules
tools/upload-semi-untethered.cjs   comment stripping, wire-cap check, save:/ upload
tools/prepare-sd.cjs         copy the kaiHEN release to the SD card
tools/kaihen-release.cjs     download / install kaiHEN releases (GitHub or local)
tools/update-kaihen.cjs      release layout checks and the kaihen/ cache update
tools/zip.cjs                dependency-free download and ZIP extraction
tools/console-host.cjs       read/write tools/console-host.txt
launch/, start-gui.*, stop-gui.*   start/stop scripts
kaihen/                      cached kaiHEN release (not committed)
```

## Credits

The exploit chain and the Lua modules build on `ns2jb` (pepsipu, kurumuz), `kaiHEN` / `libounce`
(ouncebrew team), `CivSwitchFS` (Slapah, ItsNerisma, s8n), `switch-artemis-launcher` (alula) and
`seedsow-semi-untethered` (rushinz).

Biggest thanks to rushinz for improving upon my original exploit.
