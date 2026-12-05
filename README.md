# Claude RC

A tiny macOS menu bar app that keeps [Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) servers running for your project folders — so you can pick up work on your Mac from your phone or another laptop, even with the lid closed.

> **Unofficial.** Claude RC is a community project. It is not made, endorsed or supported by Anthropic. It only runs the `claude` CLI you already have installed.

<p align="center">
  <img src="docs/menu.png" alt="Claude RC menu: two folders connected, stay awake with the lid closed turned on" width="412">
</p>

`2/2 ☕` in the menu bar means both registered folders are connected and the Mac is being kept awake.

## The problem it solves

You leave your desk, open the Claude app on your phone, and want Claude Code to keep working on your Mac. [`claude remote-control`](https://code.claude.com/docs/en/remote-control) (`claude rc`) makes that possible — but only if everything on the Mac is still in place. In practice, it usually isn't:

| Without Claude RC | With Claude RC |
| --- | --- |
| **You forget to start it.** You're already on the subway when you realize no `claude rc` is running, so your projects don't show up in the app. | Servers start by themselves at login, for every folder you registered. |
| **One terminal window per project.** Three projects means three windows to open, keep alive and not close by accident. A reboot or a closed tab takes them all down. | One menu bar icon runs and supervises them all, and restarts any that exit. |
| **Closing the lid kills everything.** On power with no external monitor, a MacBook sleeps 1–3 seconds after you close it, and every remote session drops. `caffeinate` and most keep-awake apps don't prevent this. | One toggle keeps the Mac awake with the lid closed — with a fail-safe so it can't get stuck that way in your bag. |
| **It fails silently.** The CLI isn't logged in, or a new folder is waiting for a `y/N` trust answer in a window you can't see. You only find out from your phone, when it's too late to fix. | The menu shows 🔴 and the reason before you leave, and opens Terminal so you can fix it in one step. |
| **"Which folders did I set up again?"** Paths have to be typed out by hand. | It suggests folders from your own Claude Code history, most recent first. |
| **"Is it actually connected?"** You can't tell from a terminal you closed. | The menu bar shows `2/2` connected at a glance, with the session count per folder. |

In short: **set it up once, close the lid, and your Mac stays reachable from your phone.**

## Features

- **One `claude rc` per folder, supervised.** Starts a server for every registered folder, shows live status (connecting, connected, session count, reconnecting), and restarts a crashed server with backoff (5 s → 15 s → … → 5 min).
- **Starts at login.** Optional LaunchAgent, on by default.
- **Folder suggestions from your Claude history.** Reads the working directories of your past conversations in `~/.claude/projects` and lists the most recently used ones, with conversation counts. Worktrees, temporary folders and folders that no longer exist are skipped.
- **Stay awake with the lid closed.** One toggle keeps the Mac awake when the lid is closed, with a fail-safe that turns sleep back on if the app dies, and an automatic off switch on low battery.
- **Up-front checks instead of silent failures.** If the CLI is logged out or a folder is not trusted yet, the menu says so and opens Terminal for you to fix it. The server starts on its own within 30 seconds of the fix.
- **Plays well with terminals.** A `claude rc` you started yourself in a registered folder is detected and shown as running in Terminal, not duplicated.

## Requirements

- macOS 13 or later on Apple silicon
- [Claude Code](https://code.claude.com) installed and on your `PATH` in zsh
- A claude.ai plan that includes Remote Control, and the CLI logged in (`claude auth login`)
- Xcode or the Command Line Tools, to build from source (`xcode-select --install`)

## Install

### Homebrew

```bash
brew install bradreelee/tap/claude-rc
open "$(brew --prefix)/opt/claude-rc/Claude RC.app"
```

You only need the `open` command once. On first launch the app turns on launch at login and links itself into `~/Applications`, so from then on it starts with your Mac and shows up in Spotlight and Launchpad.

Homebrew builds the app from source on your Mac, so there is no Gatekeeper warning. It needs up-to-date Command Line Tools, and if Xcode is installed, an up-to-date Xcode too — Homebrew refuses to build with an older Xcode even when the Command Line Tools are current.

Upgrade with `brew upgrade claude-rc`, then quit and reopen the app. Launch at login and the `~/Applications` link keep working across upgrades.

### From source

```bash
git clone https://github.com/bradreelee/claude-rc-bar.git
cd claude-rc-bar
./build.sh
open "/Applications/Claude RC.app"
```

`build.sh` compiles `main.swift` with `swiftc`, ad-hoc signs the bundle and copies it to `/Applications/Claude RC.app`. Run it again after pulling changes. `./build.sh --no-install` only builds `./Claude RC.app`.

## Usage

1. Click the antenna icon in the menu bar.
2. Open **Add a folder from your Claude history** and pick a folder, or choose **Add a folder…** to browse.
3. Wait for 🟢 **Connected**. The folder now appears in the Claude mobile app and on claude.ai/code.
4. To work with the lid closed, plug in power and turn on **☕ Stay awake with the lid closed**. The first time, macOS asks for your administrator password (see [How staying awake works](#how-staying-awake-works)).

Each folder has a submenu to start, stop or restart its server, open it on claude.ai, reveal it in Finder, view its log, or remove it.

| Status | Meaning |
| --- | --- |
| 🟢 Connected · N sessions | The server is registered with claude.ai. N is the number of sessions currently attached. |
| 🟢 Running in Terminal | A `claude rc` you started yourself is serving this folder. |
| 🟡 Connecting / Reconnecting | The server is starting or recovering from a network drop. |
| 🟡 Restarting in Ns | The server exited and will be restarted. |
| 🔴 Login required | Run **Log in from Terminal…** in the menu. |
| 🔴 Folder not trusted | Use **Trust this folder in Terminal…**, answer `y`, then `/exit`. |

## How it works

### Running the servers

For each folder the app runs:

```sh
/bin/zsh -lic 'cd <folder> && exec claude remote-control --spawn=same-dir'
```

- **`zsh -lic`** loads your login and interactive config (`~/.zprofile`, `~/.zshrc`). Apps launched from Finder or at login get a minimal `PATH`. Without this, remote sessions could not find `node`, `npm` or anything installed via Homebrew, nvm or similar.
- **`--spawn=same-dir`** skips the interactive spawn-mode prompt. New remote sessions run in the folder itself. Use `--spawn=worktree` in the source if you prefer isolated git worktrees.
- Output goes to `~/Library/Logs/ClaudeRCBar/<folder>.log`. The status shown in the menu is parsed from it.

Before starting, the app checks `claude auth status` and the folder's trust flag in `~/.claude.json`, because in either case `claude rc` would stop or exit without anyone seeing why.

### How staying awake works

Closing the lid without an external display puts a Mac into clamshell sleep, and the usual tools do not prevent it. Power assertions — what `caffeinate` and most keep-awake apps create — only stop *idle* sleep. In testing, a Mac holding such assertions still slept one to three seconds after the lid closed.

What does prevent it is:

```sh
sudo pmset -a disablesleep 1
```

That setting needs root and survives the app that set it, so Claude RC adds two safeguards:

1. **A narrow sudoers rule.** The first time you turn the feature on, the app asks for your administrator password once and installs `/etc/sudoers.d/claude-rc-bar`. The file is checked with `visudo` before it is installed. It lets your user run exactly these two commands without a password, and nothing else:

   ```
   <you> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0
   ```

2. **A fail-safe.** A separate LaunchAgent (`local.claude-rc-bar.failsafe`) runs every 10 seconds. If Claude RC turned sleep off and the app is no longer running — it crashed, was force-quit, or was deleted — the agent turns sleep back on. It only acts on state Claude RC created, so it never fights other apps that use the same setting.

The feature also turns itself off when the Mac runs on battery at 20% or less, so a Mac put in a bag by mistake does not drain or overheat. Quitting the app turns sleep back on. The toggle is remembered, so it comes back on the next time the app starts.

> Leave the Mac plugged in while it works with the lid closed, and turn the feature off before putting it in a bag.

### Folder suggestions

Every Claude Code conversation is stored as `~/.claude/projects/<project>/<session>.jsonl`, and its first lines record the working directory (`cwd`). The app reads the first 64 KB of each file, counts conversations per folder, and sorts the folders by last use. Nothing leaves your Mac.

## Files

| Path | Purpose |
| --- | --- |
| `~/Library/Application Support/ClaudeRCBar/config.json` | Registered folders and the stay-awake setting |
| `~/Library/Application Support/ClaudeRCBar/keepawake.on` | Present while the app has sleep turned off. Read by the fail-safe |
| `~/Library/Logs/ClaudeRCBar/*.log` | Output of each `claude rc` server |
| `~/Library/LaunchAgents/local.claude-rc-bar.plist` | Launch at login |
| `~/Applications/Claude RC.app` | Link to the Homebrew copy, for Spotlight and Launchpad (Homebrew installs only) |
| `~/Library/LaunchAgents/local.claude-rc-bar.failsafe.plist` | Stay-awake fail-safe |
| `/etc/sudoers.d/claude-rc-bar` | Password-free `pmset -a disablesleep 0/1` (only if you turned stay-awake on) |

## Uninstall

Quit Claude RC from its menu first. That stops the servers and turns sleep back on. Then:

```bash
launchctl bootout gui/$(id -u)/local.claude-rc-bar.failsafe
rm -f ~/Library/LaunchAgents/local.claude-rc-bar.plist ~/Library/LaunchAgents/local.claude-rc-bar.failsafe.plist
rm -rf "/Applications/Claude RC.app" ~/Library/Application\ Support/ClaudeRCBar ~/Library/Logs/ClaudeRCBar
sudo rm -f /etc/sudoers.d/claude-rc-bar
```

If you installed with Homebrew, run `brew uninstall claude-rc` instead of removing `/Applications/Claude RC.app`, and delete the `~/Applications/Claude RC.app` link the app created.

If you removed the app while sleep was still off, run `sudo pmset -a disablesleep 0`.

## Limitations

- The menu is available in English and Korean, following your first preferred system language. Contributions for other languages are welcome.
- Assumes zsh as your login shell.
- Apple silicon only. `build.sh` targets `arm64`.
- The status is parsed from the CLI's human-readable output, so it may need updating when Claude Code changes that output.
- Remote Control itself drops and reconnects from time to time. Claude RC restarts servers that exit, but it cannot fix connection drops inside a running server.

## License

[MIT](LICENSE)
