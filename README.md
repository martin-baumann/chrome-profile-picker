# Profile Picker for Chrome

A tiny macOS app that sends every link you click to the right Chrome profile.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/picker-dark.png">
    <img src="docs/picker-light.png" width="400" alt="The picker: the site's icon and address on top, then the Chrome profiles Personal, Work, Client – Acme and Side project with number keys 1 to 4, and a switch to always use the chosen profile for github.com">
  </picture>
</p>

Set it as your default browser. When you click a link in any app (Slack, Mail,
Messages, your editor, ...):

- **If a rule matches the site**, the link opens straight in that rule's Chrome profile.
- **Otherwise** a small picker appears at the mouse with your Chrome profiles
  (picture, name and number). Press `1`–`9`, `↩` or click to open the link there.
  Hold `⌥` while choosing, or flip the "Always use for …" switch, to remember the
  site, and it won't ask again. `esc` or a click elsewhere drops the link.

There's no window, Dock icon or menu bar item: it only shows up when it needs you.

## Install

Requires macOS 13+, Google Chrome and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/martin-baumann/chrome-profile-picker.git
cd chrome-profile-picker
./scripts/build.sh --make-default   # builds, installs to ~/Applications, asks macOS to make it the default browser
```

Click **Use "Profile Picker for Chrome"** in the dialog macOS shows.

## Rules

Rules live in `~/.config/chrome-profile-picker/rules.json` and are re-read for every
link, so edits apply immediately:

```json
{
  "fallback": "ask",
  "rules": [
    { "hosts": ["youtube.com", "youtu.be"], "profile": "Personal" },
    { "hosts": ["github.com", "vercel.com"], "profile": "Work" }
  ]
}
```

- `hosts`: a host matches itself and all its subdomains (`youtube.com` also covers `www.youtube.com`, `m.youtube.com`).
- `profile`: the profile's name as Chrome shows it, or its folder name (`Default`, `Profile 1`, ...).
- `fallback`: `"ask"` shows the picker, `"last-used"` opens in Chrome's last-used profile, or a profile name.

## Site icons

The picker shows the site's icon, taken from Chrome's own local icon cache when any
profile has visited the site (instant, no network). Otherwise it asks the site itself
for `/favicon.ico` or the icon its homepage declares. It never fetches the link you
clicked, so one-time links (sign-in, unsubscribe) stay unused. Icons that extensions
put on tabs are ignored.

## Log

Every link is logged with the sending app, the host (never the full URL) and the
decision, in `~/Library/Logs/ChromeProfilePicker.log`. If a link opens somewhere
unexpected, look there first. No line means the link never reached the app: links
clicked inside Chrome itself are handled by Chrome.

## Uninstall

Pick another default browser in System Settings → Desktop & Dock, then delete
`~/Applications/Profile Picker for Chrome.app` and `~/.config/chrome-profile-picker`.

## License

MIT, see [LICENSE](LICENSE).
