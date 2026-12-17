# hammerspoon

Hammerspoon config that keeps window positions across display changes, as a replacement for [Stay](https://cordlessdog.com/stay/).

## What it does

- Saves the position and size of every window every 5 seconds, separately for each set of connected displays.
- After a display is connected or disconnected, or the Mac wakes up, waits until the displays have settled and puts the windows back.
- Restores maximized windows as maximized, ignoring the stale Dock gap macOS reports when the Dock auto-hides.
- Puts windows on other Spaces back when you switch to that Space (macOS does not allow moving windows on hidden Spaces).
- Undoes late moves by macOS or apps for a short time after a restore. While this is active, a small countdown badge shows in the top right corner of the main display; clicking it ends the guard phase early.
- Recognizes windows of restarted apps by their position.

## Setup

```bash
git clone https://github.com/haeringer/hammerspoon.git ~/repos/hammerspoon
ln -s ~/repos/hammerspoon/init.lua ~/.hammerspoon/init.lua
```

Hammerspoon needs Accessibility access (System Settings → Privacy & Security → Accessibility). Then choose "Reload Config" from the Hammerspoon menu.

## Hotkeys

| Keys | Action |
|---|---|
| ⇧⌥⌘↑ | Save the current layout now |
| ⇧⌥⌘↓ | Restore the saved layout |

## Files

- `init.lua`: the config; tunables are in the `cfg` table at the top.
- `~/.hammerspoon/layout.log`: moves, restores and pauses, rotated at 1 MB.
- Layouts are stored in Hammerspoon settings under `layout.layouts`.
