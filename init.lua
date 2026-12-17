-- Window layout keeper (replacement for "Stay").
-- Keeps one layout per display configuration and restores it once the
-- displays have settled after a disconnect, reconnect or display wake.

local log = hs.logger.new("layout", "info")
hs.window.animationDuration = 0

local cfg = {
  snapshotInterval = 5,        -- seconds between layout snapshots
  settleInterval   = 0.5,      -- seconds between display readings
  settleChecks     = 2,        -- identical readings in a row before restoring
  settleTimeout    = 90,       -- restore anyway after this many seconds
  repassDelays     = { 1.5, 4, 8 }, -- re-apply: macOS reports dock/menu bar insets late
  tolerance        = 12,       -- px, frame comparison tolerance
  dockHiddenInset  = 4,        -- px macOS keeps at the dock edge when the dock auto-hides
  forgetAfter      = 30 * 86400, -- drop entries of windows not seen for 30 days
  guardTime        = 60,       -- seconds after a window is back in place in which drift is undone
  guardWindow      = 300,      -- seconds after a display change or wake in which guarding applies
  persistEvery     = 3600,     -- seconds between writes when only "seen" times and titles changed
  logMaxBytes      = 1024 * 1024, -- rotate layout.log beyond this size, keeping one old copy
}

local layouts = hs.settings.get("layout.layouts") or {}
local dirty = false            -- layouts changed since the last write
local staged = {}              -- window id -> change seen once, saved when seen again
local lastSave = 0
local frozen = false           -- no snapshots while displays are changing
local generation = 0           -- invalidates timers of an earlier restore cycle
local settleTimer
local cycleSig                 -- display set the last restore cycle ran for

-- After a display change, a window's saved entry is only overwritten once the
-- window has been put back. Windows on other Spaces are invisible until the
-- user switches there, and a failed move must not replace the good layout.
local restoreActive = false
local restoreStart = 0         -- time of the last display change
local restored = {}            -- window id -> time it was first back in place
local failing = {}             -- window id -> time of first failed restore
local giveUpAfter = 120        -- seconds until a failing window is accepted as is
-- macOS moves windows of a Space again a few seconds after that Space becomes
-- visible, and some apps (e.g. iTerm2) resize after a display change. For
-- cfg.guardTime after a window was first back in place, it is put back on
-- every snapshot tick and its entry is not overwritten. Only within
-- cfg.guardWindow after the display change or wake: a window that shows up
-- later (other Space, unminimized, unhidden) is put back once and then left
-- alone, so the user can move it right away.
local function guarded(id, now)
  return restored[id] ~= nil and now - restored[id] < cfg.guardTime
     and now - restoreStart < cfg.guardWindow
end

local logFile = os.getenv("HOME") .. "/.hammerspoon/layout.log"
local function note(msg)
  log.i(msg)
  local f = io.open(logFile, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n")
    local size = f:seek("end")
    f:close()
    if size and size > cfg.logMaxBytes then os.rename(logFile, logFile .. ".1") end
  end
end

-- One-shot timers must stay referenced, otherwise the garbage collector
-- may stop them before they fire.
local pendingTimers = {} -- luacheck: ignore (only holds references)
local function after(delay, fn)
  local t
  t = hs.timer.doAfter(delay, function()
    pendingTimers[t] = nil
    fn()
  end)
  pendingTimers[t] = true
  return t
end

-- Real changes are written at once. "seen" times and titles change on every
-- snapshot and are written at most every cfg.persistEvery seconds.
local function persist(force)
  local now = os.time()
  if force or dirty or now - lastSave >= cfg.persistEvery then
    hs.settings.set("layout.layouts", layouts)
    dirty, lastSave = false, now
  end
end
hs.shutdownCallback = function() persist(true) end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function screensByUUID()
  local map = {}
  for _, s in ipairs(hs.screen.allScreens()) do map[s:getUUID()] = s end
  return map
end

local function screenSig()
  local ids = {}
  for _, s in ipairs(hs.screen.allScreens()) do ids[#ids + 1] = s:getUUID() end
  table.sort(ids)
  return table.concat(ids, "|")
end

-- Includes geometry, so a display that comes back at a temporary resolution
-- is not considered settled yet.
local function screenReading()
  local parts = {}
  for _, s in ipairs(hs.screen.allScreens()) do
    local f = s:fullFrame()
    parts[#parts + 1] = string.format("%s@%.1f,%.1f,%.1fx%.1f", s:getUUID(), f.x, f.y, f.w, f.h)
  end
  table.sort(parts)
  return table.concat(parts, "|")
end

local dock = { autohide = false, orientation = "bottom", checked = 0 }

local function refreshDock(force)
  if not force and os.time() - dock.checked < 60 then return end
  local a = hs.execute("defaults read com.apple.dock autohide 2>/dev/null") or ""
  local o = hs.execute("defaults read com.apple.dock orientation 2>/dev/null") or ""
  dock.autohide = a:match("^%s*1") ~= nil
  dock.orientation = o:match("(%a+)") or "bottom"
  dock.checked = os.time()
end

-- Area a maximized window should fill. With an auto-hiding dock, a dock-sized
-- gap reported by macOS is stale (right after a reconnect) and gets clamped.
local function usableFrame(screen)
  local ff, f = screen:fullFrame(), screen:frame()
  local left   = f.x - ff.x
  local top    = f.y - ff.y
  local right  = (ff.x + ff.w) - (f.x + f.w)
  local bottom = (ff.y + ff.h) - (f.y + f.h)
  if dock.autohide then
    local cap = cfg.dockHiddenInset
    if dock.orientation == "left" then left = math.min(left, cap)
    elseif dock.orientation == "right" then right = math.min(right, cap)
    else bottom = math.min(bottom, cap) end
  end
  return hs.geometry.rect(ff.x + left, ff.y + top, ff.w - left - right, ff.h - top - bottom)
end

local function near(a, b)
  local t = cfg.tolerance
  return math.abs(a.x - b.x) <= t and math.abs(a.y - b.y) <= t
     and math.abs(a.w - b.w) <= t and math.abs(a.h - b.h) <= t
end

local function isMaximized(frame, screen)
  return near(frame, usableFrame(screen)) or near(frame, screen:frame())
end

local function eligible(w)
  return w:isStandard() and not w:isFullScreen() and not w:isMinimized()
end

---------------------------------------------------------------------------
-- Target frames
---------------------------------------------------------------------------

local function targetFrame(e, s)
  if e.max then return usableFrame(s) end
  local ff = s:fullFrame()
  return hs.geometry.rect(ff.x + e.rel.x * ff.w, ff.y + e.rel.y * ff.h,
                          e.rel.w * ff.w, e.rel.h * ff.h)
end

---------------------------------------------------------------------------
-- Windows of restarted apps
---------------------------------------------------------------------------
-- A restarted app gets new window ids. Entries of quit apps are kept as
-- "dead". When an unknown window opens exactly where a dead window of the
-- same app sat in the current layout, it takes over that window's entries
-- in all layouts. Ambiguous matches are skipped, never guessed.

local function markDead()
  local pids, names = {}, {}
  for _, a in ipairs(hs.application.runningApplications()) do
    pids[a:pid()] = true
    local n = a:name()
    if n then names[n] = true end
  end
  local now = os.time()
  for _, entries in pairs(layouts) do
    for _, e in pairs(entries) do
      if not e.dead then
        local gone
        if e.pid then gone = not pids[e.pid] else gone = not names[e.app] end
        if gone then e.dead, e.died, dirty = true, now, true end
      end
    end
  end
end

-- After a reboot every saved window id is stale and may be reused.
do
  local out = hs.execute("sysctl -n kern.boottime") or ""
  local boot = out:match("sec = (%d+)")
  local last = hs.settings.get("layout.boot")
  if boot and last and last ~= boot then
    local now = os.time()
    for _, entries in pairs(layouts) do
      for _, e in pairs(entries) do e.dead, e.died = true, e.died or now end
    end
    dirty = true
  end
  if boot then hs.settings.set("layout.boot", boot) end
end

local function adopt(w, s, id, entries)
  for _, ents in pairs(layouts) do
    if ents[id] and not ents[id].dead then return end
  end
  local app = w:application()
  if not app then return end
  local name, title, uuid, f = app:name(), w:title(), s:getUUID(), w:frame()

  local cands = {}
  for oid, e in pairs(entries) do
    if e.dead and oid ~= id and e.app == name and e.screen == uuid
        and near(f, targetFrame(e, s)) then
      cands[#cands + 1] = oid
    end
  end
  if #cands > 1 then
    local byTitle = {}
    for _, oid in ipairs(cands) do
      if entries[oid].title == title then byTitle[#byTitle + 1] = oid end
    end
    cands = byTitle
  end
  if #cands ~= 1 then return end

  local oid = cands[1]
  for _, ents in pairs(layouts) do
    local e = ents[oid]
    if e then
      e.dead, e.died, e.pid = nil, nil, app:pid()
      ents[id], ents[oid] = e, nil
    end
  end
  dirty = true
  note(string.format("%s window %s continues as %s", name, oid, id))
end

---------------------------------------------------------------------------
-- Snapshot
---------------------------------------------------------------------------

local applyLayout              -- defined below, snapshot retries pending windows

local function snapshot(force)
  if frozen then return end
  refreshDock(false)
  local sig = screenSig()
  -- macOS can list a new display set and move windows before the screen
  -- watcher fires. Until a restore cycle has run for this display set, the
  -- window frames belong to the old set and must not be saved.
  if not force and sig ~= cycleSig then return false end
  markDead()
  local now = os.time()
  local windows = hs.window.allWindows()
  if restoreActive and not force then applyLayout(sig, true, windows) end
  local entries = layouts[sig] or {}
  layouts[sig] = entries

  for _, w in ipairs(windows) do
    local s = w:screen()
    local id = tostring(w:id())
    if s and eligible(w) and (not entries[id] or entries[id].dead) then
      adopt(w, s, id, entries)
      -- A window opened after the display change stays where it opened and
      -- is never pulled back, so the user can move or resize it freely.
      if restoreActive then restored[id] = restored[id] or 0 end
    end
    local live = entries[id] and not entries[id].dead
    local protected = restoreActive and not force and live
                      and (not restored[id] or guarded(id, now))
    -- A window larger than its display is mid-move between display sets.
    local f, ff = w:frame(), s and s:fullFrame()
    local fits = ff and f.w <= ff.w * 1.02 and f.h <= ff.h * 1.02
    if s and eligible(w) and not protected and fits then
      local app = w:application()
      local old = entries[id]
      local e = {
        app    = app and app:name() or "?",
        pid    = app and app:pid(),
        title  = w:title(),
        screen = s:getUUID(),
        max    = isMaximized(f, s),
        rel    = { x = (f.x - ff.x) / ff.w, y = (f.y - ff.y) / ff.h,
                   w = f.w / ff.w,          h = f.h / ff.h },
        seen   = now,
      }
      local changed = not old or old.dead or old.app ~= e.app or old.screen ~= e.screen
          or (old.max or false) ~= e.max
          or (not e.max and not near(f, targetFrame(old, s)))
      if changed and not force then
        -- On a disconnect macOS moves windows to the remaining display
        -- before the screen watcher fires, while the display list is still
        -- the old one. A change is kept only if the next snapshot sees the
        -- same frame; any display event in between drops it.
        local p = staged[id]
        if p and p.sig == sig and p.e.screen == e.screen
            and (p.e.max or false) == e.max and near(p.f, f) then
          entries[id], staged[id], dirty = e, nil, true
        else
          staged[id] = { sig = sig, e = e, f = f }
        end
      else
        if changed then dirty = true end
        entries[id], staged[id] = e, nil
      end
    end
  end

  -- Windows on other Spaces are not listed, so entries expire instead of
  -- being removed as soon as a window is not visible. Not right after a
  -- display change, where the saved layout is still needed.
  if not restoreActive or now - restoreStart > 3600 then
    for id, e in pairs(entries) do
      if now - (e.seen or 0) > cfg.forgetAfter then entries[id], dirty = nil, true end
    end
  end

  -- Other layouts keep entries of open windows however old, for when their
  -- displays return, and drop entries of windows gone for cfg.forgetAfter.
  for lsig, ents in pairs(layouts) do
    if lsig ~= sig then
      for id, e in pairs(ents) do
        if e.dead and now - (e.died or e.seen or 0) > cfg.forgetAfter then
          ents[id], dirty = nil, true
        end
      end
      if next(ents) == nil then layouts[lsig], dirty = nil, true end
    end
  end

  persist(force)
  return true
end

---------------------------------------------------------------------------
-- Restore
---------------------------------------------------------------------------

-- pendingOnly: touch only windows not yet back in place since the last
-- display change (windows on a Space visited for the first time, retries).
-- windows: optional result of hs.window.allWindows() from the same pass.
applyLayout = function(sig, pendingOnly, windows)
  local entries = layouts[sig]
  if not entries then return 0 end
  refreshDock(not pendingOnly)
  local screens = screensByUUID()
  local moved, now = 0, os.time()

  for _, w in ipairs(windows or hs.window.allWindows()) do
    local id = tostring(w:id())
    local e = entries[id]
    local s = e and screens[e.screen]
    local skip = pendingOnly and restored[id] and not guarded(id, now)
    if s and not e.dead and eligible(w) and not skip then
      local target = targetFrame(e, s)
      if not near(w:frame(), target) then
        local cur = w:screen()
        local f = w:frame()
        note(string.format("%s %s %s: %s %.0fx%.0f -> %s%s",
          restored[id] and "drift" or "move", e.app, id,
          cur and cur:getUUID():sub(1, 4) or "?", f.w, f.h,
          e.screen:sub(1, 4), e.max and " max" or ""))
        -- setFrame alone often resizes a window but leaves it on the wrong
        -- display, so move it across first.
        if not cur or cur:getUUID() ~= e.screen then
          w:moveToScreen(s, true, true, 0)
        end
        w:setFrame(target)
        -- Second call: the size is often clamped to the previous screen first.
        if not near(w:frame(), target) then w:setFrame(target) end
        moved = moved + 1
      end

      if near(w:frame(), target) then
        restored[id], failing[id] = restored[id] or now, nil
      else
        failing[id] = failing[id] or now
        if now - failing[id] > giveUpAfter then
          restored[id], failing[id] = now - cfg.guardTime, nil
          note(string.format("gave up on %s window %s", e.app, id))
        end
      end
    end
  end
  return moved
end

local function restoreCycle(sig, gen)
  cycleSig = sig
  local moved = applyLayout(sig)
  note(string.format("restored %d window(s) for %s", moved, sig))

  for _, d in ipairs(cfg.repassDelays) do
    after(d, function()
      if gen == generation and screenSig() == sig then applyLayout(sig) end
    end)
  end

  after(cfg.repassDelays[#cfg.repassDelays] + 2, function()
    if gen == generation then
      frozen = false
      note("snapshots resumed")
      snapshot()
    end
  end)
end

local function screenLocked()
  local p = hs.caffeinate.sessionProperties()
  local v = p and p.CGSSessionScreenIsLocked
  return v == true or v == 1
end

local function waitForStableScreens(reason)
  frozen = true
  generation = generation + 1
  local gen = generation
  local count, last, start = 0, nil, os.time()
  restoreActive, restored, failing, staged = true, {}, {}, {}
  -- A config reload is no display change, so macOS does not move windows
  -- afterwards: no guarding, the user can rearrange windows right away.
  restoreStart = reason == "startup" and os.time() - cfg.guardWindow or os.time()
  note("display change (" .. reason .. "), waiting for displays to settle")

  if settleTimer then settleTimer:stop() end
  settleTimer = hs.timer.doEvery(cfg.settleInterval, function()
    if gen ~= generation then return end
    -- While the screen is locked, window frames are unreliable. The unlock
    -- event starts a new cycle.
    if screenLocked() then start = os.time(); return end
    local reading = screenReading()
    if reading == last then count = count + 1 else count, last = 0, reading end

    if count >= cfg.settleChecks or os.time() - start > cfg.settleTimeout then
      settleTimer:stop()
      settleTimer = nil
      restoreCycle(screenSig(), gen)
    end
  end)
end

local function freeze(reason)
  frozen = true
  generation = generation + 1
  staged = {}
  if settleTimer then settleTimer:stop(); settleTimer = nil end
  note("snapshots paused (" .. reason .. ")")
end

-- Restore windows on a Space the moment the user switches to it.
LayoutSpaceWatcher = hs.spaces.watcher.new(function()
  if restoreActive and not frozen then
    local gen = generation
    after(0.2, function()
      if gen == generation and not frozen and screenSig() == cycleSig then
        applyLayout(cycleSig, true)
      end
    end)
  end
end):start()

---------------------------------------------------------------------------
-- Watchers (globals, so they are not garbage collected)
---------------------------------------------------------------------------

LayoutScreenWatcher = hs.screen.watcher.new(function()
  waitForStableScreens("screen watcher")
end):start()

local cw = hs.caffeinate.watcher
LayoutPowerWatcher = cw.new(function(event)
  if event == cw.screensDidSleep or event == cw.systemWillSleep then
    freeze("display sleep")
  elseif event == cw.screensDidLock then
    freeze("screen locked")
  elseif event == cw.screensDidWake or event == cw.systemDidWake
      or event == cw.screensDidUnlock then
    waitForStableScreens("wake")
  end
end):start()

-- If the display set changed but no screen event arrived within 10 seconds,
-- run the restore cycle anyway instead of pausing snapshots for good.
local mismatchSince
LayoutSnapshotTimer = hs.timer.doEvery(cfg.snapshotInterval, function()
  if frozen then return end
  if snapshot() == false then
    mismatchSince = mismatchSince or os.time()
    if os.time() - mismatchSince >= 10 then
      mismatchSince = nil
      waitForStableScreens("missed display change")
    end
  else
    mismatchSince = nil
  end
end)

-- Floating badge while drift guarding is active: moved or resized windows
-- jump back then. A canvas instead of a menu bar item, because menu bar items
-- of Hammerspoon can be hidden by macOS. Clicking it ends the guard phase.
local guardBadge
local function guardRemaining(now)
  local left = 0
  for id in pairs(restored) do
    if guarded(id, now) then
      local r = math.min(restored[id] + cfg.guardTime, restoreStart + cfg.guardWindow) - now
      if r > left then left = r end
    end
  end
  return left
end

LayoutGuardTimer = hs.timer.doEvery(1, function()
  local left = guardRemaining(os.time())
  if left <= 0 then
    if guardBadge then guardBadge:delete(); guardBadge = nil end
    return
  end
  if not guardBadge then
    local f = hs.screen.primaryScreen():frame()
    local w, h = 230, 28
    guardBadge = hs.canvas.new({ x = f.x + f.w - w - 12, y = f.y + 8, w = w, h = h })
    guardBadge:level(hs.canvas.windowLevels.overlay)
    guardBadge:behaviorAsLabels({ "canJoinAllSpaces", "stationary" })
    guardBadge[1] = { type = "rectangle", action = "fill",
                      fillColor = { white = 0.1, alpha = 0.8 },
                      roundedRectRadii = { xRadius = 8, yRadius = 8 } }
    guardBadge[2] = { type = "text", text = "",
                      textColor = { white = 1 }, textSize = 13,
                      textAlignment = "center",
                      frame = { x = 0, y = 5, w = w, h = h - 5 } }
    guardBadge:canvasMouseEvents(true, false)
    guardBadge:mouseCallback(function()
      restoreStart = os.time() - cfg.guardWindow
      note("drift guarding ended manually")
      if guardBadge then guardBadge:delete(); guardBadge = nil end
    end)
    guardBadge:show()
  end
  guardBadge[2].text = string.format("⟲ Fensterschutz %ds · Klick beendet", left)
end)

-- Manual fallback: save / restore the layout for the current display setup.
-- Arrow keys sit at the same place on every keyboard layout.
hs.hotkey.bind({ "shift", "alt", "cmd" }, "up", function()
  -- Ends a running settle or restore cycle. Windows still waiting on Spaces
  -- not visited yet stay pending.
  generation = generation + 1
  if settleTimer then settleTimer:stop(); settleTimer = nil end
  frozen = false
  cycleSig = screenSig()
  snapshot(true)
  note("manual save for " .. screenSig())
  hs.alert.show("Fensterlayout gespeichert")
end)

hs.hotkey.bind({ "shift", "alt", "cmd" }, "down", function()
  local n = applyLayout(screenSig())
  note(string.format("manual restore: %d window(s) for %s", n, screenSig()))
  hs.alert.show(string.format("Fensterlayout wiederhergestellt (%d)", n))
end)

refreshDock(true)
-- Windows may be displaced at load time (reload, login), so restore first
-- and save only afterwards.
waitForStableScreens("startup")
hs.alert.show("Fensterlayout-Watcher aktiv")
