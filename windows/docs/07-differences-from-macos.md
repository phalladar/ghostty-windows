# Differences from Ghostty on macOS

What still differs on purpose or because Windows leaves no other way. Anything
else that differs is a bug.

## Because of Windows

| Difference | Reason |
| --- | --- |
| Programs can't read the clipboard with OSC 52 | ConPTY doesn't pass the request on |
| `CSI ? 9001 h` (win32-input-mode) isn't supported | VT input only |
| `TERM` is `xterm-256color` | Windows has no terminfo entry for Ghostty |
| Shortcuts for the whole system don't repeat while held | They are registered with Windows, which starts them once |
| Notifications use the notification area icon | A notification with its own buttons needs an installed app with a registered identity |
| Ghostty as administrator is a separate process | Windows blocks messages from normal to elevated processes |
| No update check (`auto-update`, `check_for_updates`) | macOS uses Sparkle; there is no installer or update feed for Windows yet |

## By choice

| Difference | Reason |
| --- | --- |
| Default shortcuts are those of Ghostty on Linux | Windows keyboards have no Command key. As on Linux, some actions have no default |
| `font-size` is 12 instead of 13 | Ghostty's default outside macOS |
| Closing the last window ends Ghostty, unless a global shortcut or a quick terminal needs it. Its undo steps are lost | What Windows users expect. `quit-after-last-window-closed` changes it |
| Starting Ghostty again opens a new window instead of only showing the old one | As on Linux, see `gtk-single-instance` |
| No secure keyboard entry | Windows has no mode that hides the keyboard from other programs |
| The `macos-*` options do nothing: app icon, icon of the folder in the title, window buttons and shadow, drops on the Dock | They change parts that only macOS has |
| Without a tab bar, a magnifying glass in the title marks a zoomed split, not a button | The title bar belongs to Windows |
| The title bar has the color of Windows, not of the terminal | `window-theme = ghostty` gives it the color of the terminal |
| Renaming a tab opens a dialog instead of editing in the tab | |
| The mouse shows four arrows on the handle of a split, not a hand | Windows has no hand for dragging |
| Tab colors are in a submenu with names, not a row of circles | The usual form of a Windows menu |

## Not the same yet

| Difference | Notes |
| --- | --- |
| Pictures in the tab overview don't move | They are taken when it opens |
| Windows aren't restored after a crash or a forced end | The state is written when Ghostty exits or Windows shuts down |
| The quick terminal doesn't slide when another monitor is next to its edge | It would be seen on that monitor. It appears at once |
| The quick terminal doesn't fade while it slides | |
| No "New Ghostty Window Here" for folders in the Explorer | Needs an installer that registers it |
| No About window | `ghostty +version` shows the version |
| No automation like AppleScript and Shortcuts | |
| `quick-terminal-space-behavior` has no effect | Virtual desktops have no public interface that fits |
| Canceling the confirmation of an undone new tab uses up that step | |
