<div align="center">

# ☀️ bsync

**Your external monitors follow your MacBook's brightness. Automatically.**

Press the brightness keys and every connected monitor (and TV) changes with your MacBook.<br>
No more reaching for the buttons on the back of the monitor.

[![npm version](https://img.shields.io/npm/v/brightness-sync?color=cb3837&logo=npm&label=npm)](https://www.npmjs.com/package/brightness-sync)
[![CI](https://github.com/kushagra2503/bsync/actions/workflows/ci.yml/badge.svg)](https://github.com/kushagra2503/bsync/actions/workflows/ci.yml)
[![macOS 11+](https://img.shields.io/badge/macOS-11%2B-000000?logo=apple)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-native-0A84FF)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

</div>

```bash
npm install -g brightness-sync
bsync start
```

That's the whole setup. bsync runs quietly in the background and starts again every time you log in.

---

## Contents

- [Features](#features)
- [Install](#install)
- [Usage](#usage)
- [Matching brightness between screens](#matching-brightness-between-screens)
- [TVs and screens without DDC/CI](#tvs-and-screens-without-ddcci)
- [How it works](#how-it-works)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)
- [Development](#development)
- [License](#license)

## Features

- **Follows everything.** Brightness keys, the Control Center slider and auto-brightness all carry over to your monitors within a fraction of a second.
- **Any number of screens.** Every connected monitor is synced, each with its own settings.
- **Plug and play.** Monitors you plug in, unplug or wake from sleep are picked up automatically, with nothing to re-run.
- **Works with almost any screen.**
  - Regular monitors (Dell, LG, Samsung, BenQ, ASUS, …) are controlled over **DDC/CI**, the same channel as the monitor's own buttons.
  - **Apple displays** (Studio Display, Pro Display XDR, LG UltraFine) use macOS's own brightness control.
  - **TVs** and anything without DDC/CI get **software dimming**.
- **Per-monitor ranges.** If a monitor is brighter than your MacBook at the same percentage, cap or raise its range.
- **Light.** The background service is a ~200 KB native binary using about 0.1% CPU and 13 MB of RAM. Node.js isn't kept running.
- **Safe.** Commands are paced so monitors are never flooded, and software dimming is undone the moment bsync stops.

## Install

### Requirements

| | |
| --- | --- |
| **Mac** | Apple Silicon (M1 or later) for DDC/CI monitors. On Intel Macs, Apple displays and software dimming still work. |
| **macOS** | 11 Big Sur or later |
| **Node.js** | 18.3 or later, only for the `bsync` command ([download](https://nodejs.org) or `brew install node`) |

### From npm (recommended)

```bash
npm install -g brightness-sync
bsync start
```

macOS may show a **"Background Items Added"** notification. That's bsync registering itself to start at login.

### From source

You need the Xcode Command Line Tools (`xcode-select --install`) to compile the native helper.

```bash
git clone https://github.com/kushagra2503/bsync.git
cd bsync
npm run build          # compiles native/bsync-helper.m → prebuilt/bsync-helper
npm install -g .
bsync start
```

### Updating

```bash
npm update -g brightness-sync
bsync status           # any bsync command switches the background service to the new version
```

## Usage

```text
$ bsync status
● bsync is running (pid 70577) and starts at login

MacBook display: Color LCD at 49%

  #  Monitor       Control  Now  Follows MacBook
  1  DELL U2725QE  DDC/CI   49%  0–100%
```

| Command | What it does |
| --- | --- |
| `bsync start` | Start syncing in the background (also starts at login) |
| `bsync stop` | Stop syncing and remove the login item |
| `bsync status` | Is it running, and which screens does it control? |
| `bsync list` | Connected screens, how each is controlled, and its current brightness |
| `bsync set <display\|all> <0-100>` | Set a monitor's brightness once |
| `bsync config` | Show settings |
| `bsync config <display> --min N --max N` | Set the range a screen follows the MacBook within |
| `bsync config <display> --disable` / `--enable` | Leave a screen alone / sync it again |
| `bsync config <display> --method auto\|ddc\|software` | Force how a screen is controlled (default `auto`) |
| `bsync config <display> --reset` | Back to defaults |
| `bsync config --poll <ms>` | How often to check the MacBook brightness (default 100) |
| `bsync run -v` | Run in the foreground with a live log, for debugging |
| `bsync logs [-f]` | Show (or follow) the background log |
| `bsync uninstall` | Remove the login item, helper, config and log |

`<display>` is the number from `bsync list`, part of its name (such as `dell`), or its key.

## Matching brightness between screens

A monitor and a MacBook at the same percentage rarely look equally bright. Each screen follows the MacBook within its own range:

```
screen % = min + (max − min) × MacBook %
```

```bash
bsync config 1 --max 70      # MacBook at 100% → monitor 1 at 70%
bsync config dell --min 15   # MacBook at 0%   → the Dell never drops below 15%
```

Changes apply instantly, with no restart needed.

## TVs and screens without DDC/CI

Most TVs ignore DDC/CI, and so do some HDMI adapters. bsync detects this on its own (`bsync list` shows **Software** as the control) and dims the picture instead:

1. **Set the TV's own brightness to the brightest you'll want.** Software dimming can only make the picture darker, not raise the backlight.
2. That's it. The TV now follows the MacBook. It never goes fully black (the floor is about 5% light output).

If a monitor answers DDC/CI later (for example, it was still waking up), bsync switches it back to DDC by itself. To force a choice:

```bash
bsync config tv --method software    # always use software dimming
bsync config 2  --method ddc         # monitor accepts DDC commands but doesn't answer queries
```

## How it works

```text
     Brightness keys · Control Center · auto-brightness
                              │
                              ▼
                       MacBook display
                              │  read ~10× per second
                              ▼
                            bsync
          ┌───────────────────┼────────────────────┐
          ▼                   ▼                    ▼
       DDC/CI          DisplayServices     software dimming
          │                   │                    │
          ▼                   ▼                    ▼
      monitors         Apple displays    TVs & non-DDC screens
```

- A small native helper (Objective-C) reads the built-in display's brightness through macOS's DisplayServices framework.
- On Apple Silicon, each external display's framebuffer is matched to its `DCPAVServiceProxy` in the I/O Registry. Brightness is written as a DDC/CI *Set VCP 0x10* command through `IOAVService`.
- Writes are coalesced per monitor: holding a brightness key sends only the latest value once the previous write lands.
- Screens that don't answer a DDC/CI query fall back to scaling their gamma table. macOS undoes this automatically when the process exits.
- Hot-plug, wake from sleep and config changes trigger a rescan. A LaunchAgent (`~/Library/LaunchAgents/com.bsync.agent.plist`) keeps the helper running and starts it at login.

<details>
<summary><b>Files bsync creates</b></summary>

| Path | Purpose |
| --- | --- |
| `~/Library/Application Support/bsync/bsync-helper` | The native helper the background service runs |
| `~/Library/Application Support/bsync/config.json` | Your settings |
| `~/Library/LaunchAgents/com.bsync.agent.plist` | Login item (only while started) |
| `~/Library/Logs/bsync.log` | Background log |

</details>

## Troubleshooting

<details>
<summary><b>A monitor doesn't change brightness</b></summary>

1. Run `bsync list` and check the **Control** column.
2. If it says **DDC/CI** but nothing happens, turn on **DDC/CI** in the monitor's on-screen menu (usually under *Others* or *System*).
3. Try a direct USB-C / Thunderbolt / DisplayPort cable. Some HDMI ports, adapters and docks don't pass DDC through.
4. As a last resort, use software dimming: `bsync config <display> --method software`.

</details>

<details>
<summary><b>The screen shows "not controllable"</b></summary>

DisplayLink docks, AirPlay and Sidecar screens are virtual displays, which may support neither DDC/CI nor software dimming. Connecting the screen directly usually fixes it.

</details>

<details>
<summary><b>I changed a monitor with its buttons and it jumped back</b></summary>

That's the sync doing its job: the next MacBook brightness change sets every monitor again. To make a monitor consistently brighter or dimmer, change its range with `bsync config <display> --min N --max N`. To stop syncing one monitor, use `--disable`.

</details>

<details>
<summary><b>Nothing happens with the lid closed</b></summary>

In clamshell mode there's no built-in brightness to follow, so monitors keep their last brightness. Syncing resumes when you open the lid.

</details>

<details>
<summary><b>Seeing what's going on</b></summary>

```bash
bsync logs -f      # follow the background log
bsync stop && bsync run -v    # or run in the foreground with every change logged (Ctrl+C, then bsync start)
```

</details>

## Uninstall

```bash
bsync uninstall                    # removes the login item, helper, config and log
npm uninstall -g brightness-sync   # removes the command
```

Run `bsync uninstall` first: npm no longer runs uninstall hooks, so it can't remove the login item for you.

## Development

```bash
git clone https://github.com/kushagra2503/bsync.git && cd bsync
npm run build                    # build the universal native helper
node bin/bsync.js run -v         # run the sync loop in the foreground
./prebuilt/bsync-helper debug    # how displays were matched to their DDC channels
```

```
bsync/
├── bin/bsync.js            CLI: commands, output, argument parsing (no dependencies)
├── lib/
│   ├── agent.js            LaunchAgent (login item) management via launchctl
│   ├── config.js           config.json load/save
│   ├── helper.js           installs and calls the native helper
│   └── paths.js            file locations
├── native/
│   ├── bsync-helper.m      native helper: brightness reading, DDC/CI, software dimming, sync loop
│   └── build.sh            builds prebuilt/bsync-helper (universal arm64 + x86_64)
└── prebuilt/               build output, shipped in the npm package (not committed)
```

The npm package ships the prebuilt binary, so users don't need Xcode. `npm publish` rebuilds it automatically (`prepack`).

Issues and pull requests are welcome.

## License

[MIT](LICENSE) © Kushagra
