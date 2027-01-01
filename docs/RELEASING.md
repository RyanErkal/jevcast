# Releasing

The public install route is the source repository:
`https://github.com/RyanErkal/jevcast`.

## Before publishing

1. Set the version with `scripts/release.sh --version 1.1.0`.
2. Add a `## [1.1.0] - YYYY-MM-DD` section to `CHANGELOG.md`, or replace
   `Unreleased` with the date.
3. Run `swift test`.
4. Run `scripts/build.sh` on a Mac with Xcode 26 or later.
5. Verify the built app with:

   ```sh
   codesign --verify --deep --strict --verbose=2 "dist/Jevcast.app"
   ```

6. Do the hands-on checks below with the built app from `dist/`.
7. In Terminal on the Mac with the signing certificate, run
   `scripts/release.sh --update-only --draft-release`. It makes `dist/Jevcast.zip`
   and a draft GitHub release with it. Check the draft, then publish it.

Installed copies update from `Jevcast.zip`, so attach it before the release is
public. Without it, Update opens the release page. With a Developer ID
certificate, run `scripts/release.sh --draft-release` instead; it also makes
the notarized DMG.

Version 1.28.1 and earlier cannot update themselves. Install 1.29.0 by hand
once.

The website and README must keep the source install prompt current. Keep
release notes accurate about the artifacts that are available.

## Hands-on checks

Unit tests cannot prove these. Do them on a Mac with a real keyboard, and record which ones you did.

**First run, on a macOS user account that has never run the app:**

- [ ] The app opens from `/Applications` without bypassing Gatekeeper or
      changing macOS security settings.
- [ ] The welcome window opens by itself, and the "try it" line turns green after the shortcut opens the launcher.
- [ ] Accessibility, Microphone, Speech Recognition, Input Monitoring, and Full Disk Access buttons open the right System Settings pages.
- [ ] Open at login works after a restart.

**Launcher:**

- [ ] The shortcut opens the launcher with search focused, and the first typed characters are kept.
- [ ] Escape closes the launcher, the actions menu, and Quick Look.
- [ ] An outside click closes the launcher and does not press what is under it. Check a second display and a full-screen Space.
- [ ] Other apps get no typing, clicks, or scrolling while the launcher is open.
- [ ] Cancelling returns to the previous app. Opening an app or file keeps focus on it.
- [ ] Nothing stays on screen after closing, switching apps, an error, or a display change.
- [ ] The menu-bar icon is clear in light and dark menu bars, and shows a dot when an update is available.

**Features:**

- [ ] Window actions and direct shortcuts move real windows, including on a second display.
- [ ] Voice input transcribes speech and stops when you type.
- [ ] With a TypeSafe or OpenRouter key, a loose request such as "make this window bigger" selects a window action.
- [ ] `maps` shows the Maps app above Search Maps. `gh` shows Search GitHub first.
- [ ] **Check for Updates…** reports the right result.
- [ ] With an older signed version that has the updater (1.29.0 or later) installed, **Update to … and Restart** in the menu bar and in Settings › General installs the release and reopens Jevcast. The version is new, Accessibility and Microphone still work, and the old app is in the Trash.
- [ ] The same click with an unfinished event open in Calendar does not quit. The menu then shows **Restart to Update**.
- [ ] `port <n>` lists a real local server with CPU and memory. Picking it and pressing ⌫ twice stops it, and the launcher stays open.
- [ ] A built-in command, such as Toggle Dark Mode, runs. Empty Trash asks for a second Return.
- [ ] A command added in Settings › Library runs from the launcher.
- [ ] `notes left half` with Notes closed opens Notes, then arranges it.
- [ ] A Jev pick shows "Jev" beside it, ⌘Z undoes it, and the same request next time says "Remembered".
- [ ] Settings › AI › Usage counts a Jev request.
- [ ] A menu item of the front app, a Shortcut, a workflow, a snippet (Shift–Return pastes), a timer notification, and `:tada` all work.
- [ ] Hyper–T opens the Terminal view with a prompt in the home folder. Typing, ⌃C, ⌃[, arrow keys, ⌘C and ⌘V, scrolling, and a ⌘-clicked link work. A paste with line breaks asks first. Escape and a second Hyper–T close it, and the next Hyper–T shows the same shell. `exit` closes it, and the next Hyper–T starts a new shell.
- [ ] Start `5m test`, then quit and open Jevcast again. `timers` still lists the timer, and Cancel stops it.
- [ ] With voice on and sound playing through the built-in speakers, the speakers mute while listening and come back after. Headphones are not muted.

**Sources, AI writing, and Mail:**

- [ ] Open Mail or Calendar over another app. Click outside the panel. It dismisses without activating the control underneath. Switch panels, open Settings, and switch apps. No backdrop remains. Reopen an unfinished event and a mail draft. Neither was sent or saved as a new event.

- [ ] `scheduled tasks` lists your agents with plain-words schedules. Turn Off and Turn On change a test agent, and the row updates.
- [ ] `calendar` and `reminders` ask for access once, then list items. Join Call opens a meeting link. Complete removes a reminder.
- [ ] `remind me to test in 2 minutes` makes a reminder that notifies. `add event test tomorrow 3pm` adds an event.
- [ ] `contact <name>` lists a person. Email opens composition inside the Jevcast launcher.
- [ ] `tabs` in Safari and Chrome asks for Automation once, lists tabs, and Switch to Tab and Close Tab act on the right tab.
- [ ] With a page open, `copy link` copies it. Opening the launcher over a browser without typing shows no Automation prompt.
- [ ] With AI writing on and an OpenRouter key: `ask what is 2+2` answers. With Selected text on, Fix Spelling replaces a selection in TextEdit. With it off, no selected-text request is sent, and Settings › AI › Writing logs each request.
- [ ] `mail` without Full Disk Access shows the setup view. With it, the Inbox lists messages. Archive, Delete, Flag, Reply, and a new message act on the right message in Apple Mail. In the launcher's Mail view, ⇧⌘F forwards, ⌘N writes a new message, Return reads the message in the panel, Forward in the Reply menu and Flag and Move To in the ⋯ menu act on the message, and ⌘O does nothing. Picking a mailbox while a draft is open keeps the draft.
- [ ] An HTML newsletter shows its web images. With Load Images from the Web off in the ⋯ menu, it shows none. A link opens in the browser.
- [ ] One click on a row runs it. Moving the pointer highlights rows; a still pointer does not change the selection while ↑↓ move it. The empty launcher shows only the bar, and no square edge shows at its corners in Dark Mode.
- [ ] `every day at <two minutes from now> give me a quote` schedules a brief, and the launcher shows it in the scheduled tasks list with no notification. It runs on time, and `task results` lists it. With Mail off in Settings › AI › Writing, a mail brief reports that it needs the switch and sends nothing.
- [ ] With layered matching on, `put the chrom one on the left` moves Chrome, and Settings › AI › Usage counts the extra calls.

**Clipboard, dictation, and the Hyper key:**

- [ ] Copy text, an image, and a file. `clip` lists them, the Clipboard view previews each one, and Return copies. A copy from a password manager is not recorded.
- [ ] On macOS 26, hold Right Command in TextEdit and speak. The blue wave responds without showing text. Release the key. The pill contracts on release and fades as the text goes in. Check that the clipboard is as it was before. With Start listening on key down on, speak immediately and check the first word. A short tap or a shortcut must not transcribe or paste. Start another hold during the close and check that the new wave stays visible.
- [ ] With the Hyper key on, Caps Lock and M opens the Mail view, and Caps Lock alone types no capitals. After you turn Hyper off or quit, Caps Lock works as before. After a forced quit, the next launch puts Caps Lock back.
- [ ] Settings › Keys lists every shortcut, and `keys` in the launcher opens it.

**Automations and notch alerts (signed build only):**

- [ ] Settings › Automations › Turn On registers the runner. macOS shows it in Login Items, and Settings shows it as running.
- [ ] A script automation runs on time while Jevcast is quit.
- [ ] A Codex and a Claude agent run use the subscription sign-in. A read-only run cannot write a file.
- [ ] A Desktop tidy proposal shows each item. Approve some: Jevcast applies only those, and Undo puts them back. Undo stops when a file changed.
- [ ] A run that needs approval, or fails, shows a notch alert on a built-in display with a notch and on an external display. No system banner shows. The alert does not bring Jevcast to the front.
- [ ] Pause an automation, wait past one of its times, and resume it. No catch-up run starts.
- [ ] An automation imported from Codex starts paused. It cannot be turned on until you save it in the editor.
