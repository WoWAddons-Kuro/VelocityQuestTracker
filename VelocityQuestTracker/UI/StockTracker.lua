-- Velocity Quest Tracker: hides the Blizzard quest tracker while we are enabled.
-- KondoBags sink pattern: the stock frame is re-parented into a hidden frame, so its events keep
-- firing and nothing it owns breaks; nothing is unregistered or replaced. Disable re-parents it back.
-- Fallback (if the sink misbehaves on a client, PLAN "Stock tracker"): Hide() + HookScript("OnShow").
local ADDON_NAME, NS = ...
local Client, Util = NS.Client, NS.Util

local StockTracker = {}
NS.StockTracker = StockTracker

local sink
local originalParent = {}       -- frame -> parent it had before we swallowed it
local swallowed = false
local hooked = {}               -- frame -> true once SetParent / OnShow are hooked

-- Every Blizzard frame we take over: the objective tracker, and the standalone timed-quest countdown
-- (QuestTimerFrame; SPEC-VQT-TimedQuests draws the clock on the card instead). nil entries are skipped.
local function StockFrames()
  local list = {}
  local tracker = Client.StockTrackerFrame()
  if tracker then list[#list + 1] = tracker end
  local timer = Client.QuestTimerFrame and Client.QuestTimerFrame()
  if timer then list[#list + 1] = timer end
  return list
end

-- Desired state while swallowed: parented to the sink, hidden, alpha 0, mouse off. Blizzard pulls the
-- tracker out of the sink on Edit Mode layout refreshes (ApplySystemAnchor -> AddManagedFrame /
-- BreakFromFrameManager, reached from EDIT_MODE_LAYOUTS_UPDATED and PLAYER_SPECIALIZATION_CHANGED,
-- which can fire on a level-up mid-combat), and AnimInManagedFrames resets alpha to 1 after Alt-Z /
-- cinematics. None of these frames are protected, so re-asserting is legal in combat too; alpha 0 is
-- the belt-and-braces layer so that even a re-parent we have not caught yet draws nothing.
local reasserting = false
local function Ensure(f)
  if not swallowed or not sink or reasserting then return end
  reasserting = true
  if f:GetParent() ~= sink then f:SetParent(sink) end
  if f:IsShown() then f:Hide() end
  if f:GetAlpha() ~= 0 then f:SetAlpha(0) end
  if f:IsMouseEnabled() then f:EnableMouse(false) end
  reasserting = false
end

function StockTracker.EnsureAll()
  if not swallowed then return end
  for _, f in ipairs(StockFrames()) do Ensure(f) end
end

-- Hook every way Blizzard can undo the swallow. SetParent/Show are deferred a frame because the caller
-- (AddManagedFrame -> UpdateFrame) continues to lay the frame out after the call; fighting it mid-call
-- is pointless, next frame wins.
local function HookOnce(f)
  if hooked[f] then return end
  hooked[f] = true
  local function later(self) C_Timer.After(0, function() Ensure(self) end) end
  hooksecurefunc(f, "SetParent", function(self, parent) if swallowed and parent ~= sink then later(self) end end)
  hooksecurefunc(f, "Show", function(self) if swallowed then Ensure(self) end end)
  hooksecurefunc(f, "SetAlpha", function(self, a) if swallowed and a ~= 0 then Ensure(self) end end)
  hooksecurefunc(f, "EnableMouse", function(self, on) if swallowed and on then Ensure(self) end end)
  f:HookScript("OnShow", function(self) if swallowed then Ensure(self); later(self) end end)
end

local saved = {}   -- frame -> { alpha, mouse } before we swallowed it

function StockTracker.Swallow()
  local frames = StockFrames()
  if #frames == 0 or swallowed then return end
  if not sink then
    sink = CreateFrame("Frame", "VelocityQuestTrackerStockSink", UIParent)
    sink:Hide()
  end
  swallowed = true
  for _, f in ipairs(frames) do
    originalParent[f] = originalParent[f] or f:GetParent() or UIParent
    saved[f] = saved[f] or { alpha = f:GetAlpha(), mouse = f:IsMouseEnabled() }
    HookOnce(f)
    Ensure(f)
  end
end

function StockTracker.Release()
  local frames = StockFrames()
  if #frames == 0 or not swallowed then return end
  swallowed = false
  for _, f in ipairs(frames) do
    f:SetParent(originalParent[f] or UIParent)
    local s = saved[f]
    f:SetAlpha(s and s.alpha or 1)
    f:EnableMouse(not s or s.mouse)
    -- the tracker is always shown; the timer frame only shows itself while a timer runs (it manages
    -- that from QUEST_TIMER_UPDATE), so re-showing it empty would draw a blank header
    if f == Client.StockTrackerFrame() then f:Show() end
  end
end

function StockTracker.Apply(enabled)
  if enabled then StockTracker.Swallow() else StockTracker.Release() end
end

-- Called from the bootstrap on PLAYER_REGEN_ENABLED: nothing is deferred any more (no protected calls
-- involved), but a combat ding is exactly when Blizzard re-parents, so re-assert once on leaving combat.
function StockTracker.OnLeaveCombat()
  StockTracker.EnsureAll()
end

-- Reports the ACTUAL state of each frame, not just our flag, so a bug report can show the mismatch.
function StockTracker.Status()
  local frames = StockFrames()
  if #frames == 0 then return "stock tracker frame not found" end
  local parts = {}
  for _, f in ipairs(frames) do
    local ok = f:GetParent() == sink and not f:IsShown() and f:GetAlpha() == 0
    parts[#parts + 1] = string.format("%s[%s parent=%s shown=%s alpha=%.1f]", f:GetName() or "?",
      swallowed and (ok and "ok" or "LEAKED") or "released",
      f:GetParent() and f:GetParent():GetName() or "?", tostring(f:IsShown()), f:GetAlpha())
  end
  return (swallowed and "stock frames swallowed " or "stock tracker visible ") .. table.concat(parts, ", ")
end
