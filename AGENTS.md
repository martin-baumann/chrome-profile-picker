# AGENTS.md

Profile Picker for Chrome: a headless macOS app, set as the default browser, that
opens each clicked link in a Chrome profile chosen by rule or by a small picker.
User-facing docs are in `README.md`.

## Layout

- `Sources/Demo.swift`: `--demo <dark|light> <out.png>` renders the README
  screenshots with made-up profiles (never real Chrome data).
- `Sources/main.swift`: the app itself (AppKit, no dependencies). Sections:
  logging, Chrome profiles (read from Chrome's `Local State`), rules, site icons
  (Chrome's `Favicons` SQLite databases, then network fallback), opening in
  Chrome, picker UI, app delegate.
- `Resources/Info.plist`: bundle id `local.chrome-profile-picker`, executable
  `ProfilePicker`, `LSUIElement` (no Dock icon), registers for `http`/`https`.
- `scripts/`: the source of truth for anything an agent runs.

## Commands

| Command | Script | What it does |
|---|---|---|
| `/validate` | `./scripts/validate.sh` | Type-checks the Swift code and lints `Info.plist`. Installs nothing. |
| `/build` | `./scripts/build.sh` | Builds and installs to `~/Applications/Profile Picker for Chrome.app`, restarting it. `--make-default` also asks macOS to make it the default browser. |
| `/screenshot` | `./scripts/screenshot.sh` | Regenerates `docs/picker-dark.png` and `docs/picker-light.png` (briefly shows the picker mid-screen). Run it after visual changes to the picker. |

Run `./scripts/validate.sh` after every change, and `./scripts/build.sh` when the
change should go live on this Mac.

## Runtime files

- Rules: `~/.config/chrome-profile-picker/rules.json` (re-read per link, no restart).
- Log: `~/Library/Logs/ChromeProfilePicker.log` (sender app, host, decision; never full URLs).

## How it works (things that are easy to break)

- **Opening in a profile:** if Chrome runs, the app runs Chrome's binary with
  `--profile-directory=<dir> <url>`, which hands the link to the running Chrome.
  Otherwise it uses `open -a … --args --silent-debugger-extension-api --profile-directory=…`.
  `open -a` without `-n` ignores `--args` when Chrome is already running.
- **Picker focus:** it's a non-activating `NSPanel`, so it takes the keyboard
  without pulling the user out of the app they clicked in, including full-screen
  apps. It closes only on Esc or a click outside (global mouse monitor). Taking a
  screenshot counts as a click outside.
- **Site icons:** only icons Chrome downloaded from `http(s)` URLs are used.
  Extensions (e.g. Claude in Chrome) replace tab icons with `data:` icons that
  Chrome caches for the page. Network fallback fetches only the site root and
  `/favicon.ico`, never the clicked URL (one-time links).
- **Default browser:** one `setDefaultApplication(…, "http")` call; macOS switches
  http and https together after the user confirms. Changing the bundle id makes
  macOS treat it as a new app, so the user has to confirm again.

## Privacy

This repo may be published. Keep personal details (names, emails, profile names,
local paths beyond `~`) out of committed files; examples use "Personal"/"Work".

## Before committing

Check whether the session's changes affect anything documented here or in
`README.md` (layout, commands, runtime files, behavior). If so, suggest updates
before committing.
