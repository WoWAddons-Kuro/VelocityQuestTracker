-- Velocity Quest Tracker: the model. Derived entirely from the client's quest snapshot plus
-- a little memory (last counts, activity timestamps, insertion order). Rebuilt once per frame
-- when dirty; the view reads Model.Current() and never touches the client.
--
-- Categories (PLAN "Actionable vs nearby"):
--   turnin   : quest.isComplete                          -> part 1, grouped by zoneName (M1) / finisher place (M3)
--   active   : not complete AND GetTime() - lastActivityAt < ActiveWindowSeconds  -> part 2 block
--   nearby   : not complete, not active, zoneName == current zone                   -> part 3 line view
--   other    : not complete, not active, zoneName ~= current zone                   -> part 4, grouped by zoneName
--
-- Slot stability: VQT_Model_Order keeps the questID insertion order across rebuilds; a quest
-- first seen is appended. Objective order is Blizzard's index order and never changes.
local ADDON_NAME, NS = ...
local Util, Client = NS.Util, NS.Client

local Model = {}
NS.Model = Model

local current = nil                 -- VQT_Model_Snapshot (see Build)
local lastCounts = {}               -- questID -> { [objIndex] = have }
local lastActivityAt = {}           -- questID -> GetTime()
local recentUnits = {}              -- questID -> objIndex -> { [unitIndex] = GetTime() }  (units that popped recently)
local order = {}                    -- questID -> insertion rank
local nextRank = 1
local knownQuestIDs = {}            -- questID -> true  (quests seen in a previous snapshot)
local wasComplete = {}              -- questID -> bool  (isComplete at the last build; detects becoming complete)
local graceStartAt = {}             -- questID -> GetTime() it was accepted or became complete (out-of-zone grace; persisted, refreshed at login)
local turninArrivedAt = {}          -- questID -> GetTime() when it dropped from its card onto the turn-in LINE (flash)
local lastCategory = {}             -- questID -> category at the last build (detects the card -> line transition)
local wasWatched = {}               -- questID -> bool  (stock tracked flag at the last build; a new watch = Touch; persisted so login is not "all newly tracked")
local primed = false                -- first snapshot taken (so a login full-log is not "all new")
local restored = true               -- false between LoadState and the first build: that build re-creates the logout cards (see DiffCounts)
local restoredCard = {}             -- questID -> true  (card restored at login; lets Categorise keep it a block until its window ends)
local dirtyState = {}
local listeners = {}                -- fn(snapshot, changes)
local focusSet = nil                -- questID -> true | nil (inter-addon focus input)

function Model.OnChanged(fn) listeners[#listeners + 1] = fn end

-- Persistence --------------------------------------------------------------------------
-- The view must come back the way it was after /reload or relog, so the activity memory lives in
-- VelocityQuestTrackerCharDB.model. GetTime() is session uptime; stored values are converted to
-- epoch seconds (time()) and back, so a 300 s window survives a reload with the right remainder.
--   VQT_ModelStore = { lastActivityAt = { [questID] = epoch }, recentUnits = { [questID] = { [objIndex] = { [unit] = epoch } } },
--                      order = { [questID] = rank }, nextRank, wasComplete = { [questID] = bool }, lastCategory = { [questID] = category },
--                      lastCounts = { [questID] = { [objIndex] = have } }, known = { [questID] = true },
--                      wasWatched = { [questID] = bool }, graceStartAt = { [questID] = epoch } }
-- Login restore: the first build after LoadState re-creates exactly the cards of lastCategory (see DiffCounts).
local function EpochOffset() return time() - GetTime() end   -- epoch = GetTime() + offset

local function LoadState()
  local store = NS.chardb and NS.chardb.model
  if not store then return end
  local off = EpochOffset()
  for qid, epoch in pairs(store.lastActivityAt or {}) do lastActivityAt[qid] = epoch - off end
  for qid, objs in pairs(store.recentUnits or {}) do
    recentUnits[qid] = {}
    for oi, units in pairs(objs) do recentUnits[qid][oi] = {}; for u, epoch in pairs(units) do recentUnits[qid][oi][u] = epoch - off end end
  end
  for qid, rank in pairs(store.order or {}) do order[qid] = rank end
  -- Known = quests present in the log at the last SAVED build. Restored from its own table (not from
  -- order, which keeps a slot rank for any quest ever seen): a quest accepted in the same second as a
  -- /reload was found in order, counted as not-new, and never got its accept Touch (owner 2026-11-20,
  -- The Restless Dead). Older stores without the table fall back to order so a reload is not "all new".
  for qid in pairs(store.known or store.order or {}) do knownQuestIDs[qid] = true end
  nextRank = store.nextRank or nextRank
  for qid, v in pairs(store.wasComplete or {}) do wasComplete[qid] = v end
  for qid, v in pairs(store.lastCategory or {}) do lastCategory[qid] = v end
  for qid, counts in pairs(store.lastCounts or {}) do lastCounts[qid] = counts end
  for qid, v in pairs(store.wasWatched or {}) do wasWatched[qid] = v end
  for qid, epoch in pairs(store.graceStartAt or {}) do graceStartAt[qid] = epoch - off end
  restored = false                 -- the next DiffCounts is the login/reload restore build
  -- Known quests restored, so the first build after reload diffs against the saved state instead of
  -- treating the whole log as new.
  primed = next(knownQuestIDs) ~= nil
end

local function SaveState()
  if not NS.chardb then return end
  local off = EpochOffset()
  local store = { lastActivityAt = {}, recentUnits = {}, order = order, nextRank = nextRank, wasComplete = wasComplete, lastCategory = lastCategory, lastCounts = lastCounts, known = {},
                  wasWatched = wasWatched, graceStartAt = {} }
  for qid in pairs(knownQuestIDs) do store.known[qid] = true end
  for qid, t in pairs(lastActivityAt) do store.lastActivityAt[qid] = t + off end
  for qid, t in pairs(graceStartAt) do store.graceStartAt[qid] = t + off end
  for qid, objs in pairs(recentUnits) do
    store.recentUnits[qid] = {}
    for oi, units in pairs(objs) do store.recentUnits[qid][oi] = {}; for u, t in pairs(units) do store.recentUnits[qid][oi][u] = t + off end end
  end
  NS.chardb.model = store
end

function Model.Init() LoadState() end

local function Settings() return NS.db and NS.db.settings or {} end

-- Inter-addon: nil clears the focus; a table of questIDs (array or set) restricts the view.
function Model.SetFocus(ids)
  if ids == nil then focusSet = nil
  else
    focusSet = {}
    for k, v in pairs(ids) do
      if type(v) == "number" then focusSet[v] = true elseif v == true then focusSet[k] = true end
    end
  end
  Model.MarkDirty("focus")
end

function Model.HasFocus() return focusSet ~= nil end

local function Rank(questID)
  if not order[questID] then order[questID] = nextRank; nextRank = nextRank + 1 end
  return order[questID]
end

local function Touch(questID, now) lastActivityAt[questID] = now end

-- True when any unit of this quest landed within the active window (recentUnits stamps from
-- DiffCounts). The only kind of activity a diffuse-work quest may take the block for.
function Model.HasRecentUnits(questID, now)
  local window = Settings().ActiveWindowSeconds or 300
  local objs = recentUnits[questID]
  if not objs then return false end
  for _, units in pairs(objs) do
    for _, at in pairs(units) do if (now - at) < window then return true end end
  end
  return false
end

-- Compare snapshot counts to the last build. Returns changes = { { questID, objIndex, from, to }, ... }
local function DiffCounts(quests, now)
  local changes = {}
  local seen = {}
  -- Login / reload restore (owner 2026-12-02): the panel must come back showing EXACTLY the cards it
  -- showed at logout, however long the logout was, with each card's clock refreshed to a full window.
  -- Before this, wasWatched was session-only, so every tracked quest was Touched on the first build
  -- ("the flag turned on") and a dozen lines re-expanded into cards at every login.
  local restoring = not restored and primed
  restored = true
  for _, q in ipairs(quests) do
    seen[q.questID] = true
    local prev = lastCounts[q.questID]
    local isNew = not knownQuestIDs[q.questID]
    if isNew and primed then Touch(q.questID, now); graceStartAt[q.questID] = now end      -- accepted during play -> active
    -- Became complete since the last build (last unit landed, or an errand quest that is complete on
    -- accept): that is activity too, so the quest shows as a hand-in card before it joins the line.
    if primed and q.isComplete and not wasComplete[q.questID] then Touch(q.questID, now); graceStartAt[q.questID] = now end
    wasComplete[q.questID] = q.isComplete and true or false
    -- Tracked == active (owner, 2026-11-20): the player ticking "track" in the quest log is activity.
    -- Any build where the flag turned on since the last one is a Touch. wasWatched is persisted, so
    -- the first build after login compares against the real logout state: a quest tracked at logout
    -- is NOT "newly tracked" here.
    if q.isWatched and not wasWatched[q.questID] then Touch(q.questID, now) end
    wasWatched[q.questID] = q.isWatched and true or false
    if restoring then
      local was = lastCategory[q.questID]
      if was == "active" or was == "turnin_card" or was == "other_card" then
        -- Was a card at logout: refresh its clock(s) so it holds for a full window from now, and
        -- flag it so Categorise gives a diffuse-work quest its block back without a fresh drop.
        Touch(q.questID, now)
        if was == "other_card" or graceStartAt[q.questID] then graceStartAt[q.questID] = now end
        restoredCard[q.questID] = true
      elseif was then
        -- Was a line at logout: stays a line. Whatever activity stamp survived the logout is dropped so
        -- the window remainder (or the login Touch above) cannot re-expand it.
        lastActivityAt[q.questID] = nil
      end
    end
    local cur = {}
    for _, o in ipairs(q.objectives) do
      cur[o.index] = o.have
      local before = prev and prev[o.index]
      if before ~= nil and o.have > before then
        changes[#changes + 1] = { questID = q.questID, objIndex = o.index, from = before, to = o.have }
        Touch(q.questID, now)
        recentUnits[q.questID] = recentUnits[q.questID] or {}
        recentUnits[q.questID][o.index] = recentUnits[q.questID][o.index] or {}
        for u = before + 1, o.have do recentUnits[q.questID][o.index][u] = now end
      end
    end
    lastCounts[q.questID] = cur
    knownQuestIDs[q.questID] = true
  end
  -- forget quests that left the log
  for qid in pairs(knownQuestIDs) do
    if not seen[qid] then
      knownQuestIDs[qid] = nil; lastCounts[qid] = nil; lastActivityAt[qid] = nil; recentUnits[qid] = nil; order[qid] = nil; wasComplete[qid] = nil; turninArrivedAt[qid] = nil; lastCategory[qid] = nil; wasWatched[qid] = nil; graceStartAt[qid] = nil
    end
  end
  primed = true
  return changes
end

-- Hand-in place for a complete quest: place (sub-zone for display), zone (parent zone for the
-- in-zone test), finisher NPC/object name, finisher spawn (VQT_SpawnYards, for the card's range spark).
-- QuestieDB when Location knows the quest; else the quest-log header zone and nil name/spawn (M1).
function Model.PlaceFor(q)
  local Location = NS.Location
  if Location and Location.IsAvailable and Location.IsAvailable() then
    local f = Location.FinisherFor(q.questID)
    if f and f.spawn then
      -- distance spawn = the NEAREST of the finisher's coordinates (not spawns[1]); Gubber Blump 10216
      -- has several and [1] was 300+ yd from where he stands (owner 2026-11-22)
      local nearest, best = f.spawn, math.huge
      local Position = NS.Position
      if Position and Position.Current() and f.spawns then
        for _, s in ipairs(f.spawns) do
          local d = Position.DistanceTo(s)
          if d and d < best then best, nearest = d, s end
        end
      end
      return Location.PlaceNameForArea(f.spawn.areaID) or q.zoneName, Location.ZoneNameForArea(f.spawn.areaID) or q.zoneName,
        f.source and f.source.name or nil, nearest
    end
  end
  -- no finisher data: the header zone, unless the header is a sort (Cooking / Fishing / Shaman)
  local z = Model.HeaderZoneOrNil(q)
  return z, z, nil, nil
end

-- Zone names where a quest's REMAINING work is (QuestieDB spawn zones of unfinished objectives).
-- Falls back to { q.zoneName } (the quest-log header) when QuestieDB does not know the quest.
-- "Humble Beginnings" is accepted in Stormwind, filed under Stormwind in the log, but its compass is
-- in Westfall: with QuestieDB it is a Westfall quest here.
--
-- Diffuse work (owner 2026-11-22, Auberdine): "Thelsamar Blood Sausages" wants boar / bear / spider
-- drops, which fall from those mob families in ELEVEN zones, so spawn attribution made it an in-zone
-- quest everywhere, and a spider near the dock kept proximity-touching it into the active block.
-- Rule: the quest IS in zone (its items do drop here -- the nearby lines with range are useful), but
-- being near a spawn means nothing for a quest that spawns everywhere, so q.diffuseWork marks it and
-- ProximityTouch skips it. Kills, tracking and a click still promote it. The zone list is kept.
local MAX_SPECIFIC_WORK_ZONES = 3

-- The quest-log header is a ZONE for most quests but a SORT for profession / class quests ("Cooking",
-- "Fishing", "Shaman"). The sort stays the LABEL (the "+1 in Fishing" line is right as a category),
-- but it is not a PLACE: Gaffer Jacks could never be in-zone, so it never got a card (owner
-- 2026-11-22). Place for a sort-filed quest = QuestieDB's spawns (WorkZonesFor), then QuestieDB's
-- own zoneOrSort, then the FINISHER's zone (Gaffer Jacks are fished -- no drop spawns -- and its
-- zoneOrSort is the Fishing sort; Wizbang stands in Auberdine, so it is a Darkshore quest; owner
-- 2026-11-25), then -- last -- the header, flagged q.noPlace so Categorise can treat "tracked" as the
-- only signal it will ever get.
function Model.HeaderZoneOrNil(q)
  local Location = NS.Location
  if not (Location and Location.IsAvailable and Location.IsAvailable()) then return q.zoneName end
  if Location.IsZoneName(q.zoneName) then return q.zoneName end
  q.headerIsSort = true
  local z = Location.QuestZoneName(q.questID)
  if z then return z end
  local f = Location.FinisherFor(q.questID)
  if f and f.spawn then z = Location.ZoneNameForArea(f.spawn.areaID) end
  if z then return z end
  q.noPlace = true
  return q.zoneName
end
local HeaderZoneOrNil = Model.HeaderZoneOrNil

function Model.WorkZonesFor(q)
  local Location = NS.Location
  local names = {}
  if Location and Location.IsAvailable and Location.IsAvailable() then
    for areaID in pairs(Location.WorkZonesForQuest(q)) do
      local name = Location.ZoneNameForArea(areaID)
      if name then names[#names + 1] = name end
    end
    table.sort(names)
    q.diffuseWork = #names > MAX_SPECIFIC_WORK_ZONES
  end
  if #names == 0 then local z = HeaderZoneOrNil(q); if z then names[1] = z end end
  return names
end

local function Categorise(q, now, zone)
  -- A running quest timer is ALWAYS a card (SPEC-VQT-TimedQuests decision 1): no zone test, no activity
  -- window. The clock is the most time-critical thing in the log and must never age onto a line.
  -- A COMPLETE timed quest (carry X to Y before it burns: complete on accept, timer runs until hand-in)
  -- is a hand-in card with the clock on it.
  if q.timerRunning then return q.isComplete and "turnin_card" or "active" end
  -- A sort-filed quest nothing can place (Gaffer Jacks: fished, so no spawns; zoneOrSort is a sort;
  -- owner 2026-11-25): it can never be in-zone, so TRACKED is the whole signal. Tracked -> a card under
  -- its own "+1 in Fishing" line (the other_card path); untracked -> that line alone.
  if q.noPlace and q.isWatched then return "other_card" end
  local at = lastActivityAt[q.questID]
  local window = Settings().ActiveWindowSeconds or 300
  local recentlyActive = at and (now - at) < window
  -- Active is IN-ZONE only (owner, 2026-11-20): a tracked/recent quest whose remaining work is in
  -- another zone is listed under that zone, not in the block. A complete quest's "zone" for this
  -- purpose is where it is handed in.
  local inZone = false
  for _, name in ipairs(q.workZones) do if name == zone then inZone = true break end end
  -- Complete quests: a card (part 2, showing the hand-in place) while recently active, then the
  -- turn-in line. Becoming complete counts as activity (DiffCounts touches it), so a freshly
  -- finished quest -- or an errand quest accepted already complete -- always shows as a card first.
  -- Out-of-zone grace (owner, 2026-11-20): a quest that was just ACCEPTED or just BECAME COMPLETE
  -- keeps a block for ErrandGraceSeconds even when its work / hand-in is in another zone -- but drawn
  -- in part 4 under that zone's "+N in Zone" line ("other_card"), so the zone is the heading and the
  -- player does not lose track of an errand picked up in Stormwind for Westfall.
  local grace = Settings().ErrandGraceSeconds or 120
  local stamp = graceStartAt[q.questID]
  local inGrace = stamp and (now - stamp) < grace
  if q.isComplete then
    local handInZone = q.turninZone
    local handInHere = handInZone == nil or handInZone == zone
    -- A TRACKED complete quest whose hand-in is in this zone keeps its card for as long as it is
    -- tracked (owner 2026-11-21): it is the next thing to do here, and ageing it onto the line also
    -- auto-untracked it. Untracking it (or a dismiss click, which clears the watch) drops it to the line.
    if handInHere and (recentlyActive or q.isWatched) then return "turnin_card" end
    if recentlyActive and inGrace then return "other_card" end
    -- Dropped from the card onto the line just now (previous build had it as a card): stamp the
    -- arrival so the view can flash its square. Quests that were already on the line at login, or
    -- that never had a card, are not stamped.
    if lastCategory[q.questID] == "turnin_card" or lastCategory[q.questID] == "other_card" then turninArrivedAt[q.questID] = now end
    return "turnin"
  end
  -- A diffuse-work quest (see WorkZonesFor) never takes a block on the strength of being here: it is
  -- "here" in a dozen zones. Only a COUNT change (a drop landed) earns it the block, via the recent
  -- unit stamp; a reload Touch on its tracked flag, or a click, lists it nearby with its items instead.
  -- A card RESTORED at login (RestoreCard) keeps its block for the fresh window even if its unit
  -- stamps have aged out while logged off; the flag dies with the window.
  if not recentlyActive then restoredCard[q.questID] = nil end
  if recentlyActive and inZone and (not q.diffuseWork or q.hasRecentUnits or restoredCard[q.questID]) then return "active" end
  if recentlyActive and inGrace then return "other_card" end
  if inZone then return "nearby" end
  return "other"
end

-- Proximity is activity (owner 2026-11-21: killing Harvest Watchers with the quest still sitting in
-- "nearby", marker at the near end of the spark). Before this, active was TIME only -- a kill, accept,
-- track or click -- so a quest you were standing in the middle of stayed a nearby line until the
-- first count change, and dropped back after ActiveWindowSeconds while you were still there.
-- Rule: an unfinished objective with a spawn within ActiveProximityYards of the player Touches the
-- quest on every build (builds run on each >= 15 yd movement report), so it holds the block while
-- you are among the work and ages out on the normal clock once you walk away. 0 = off.
local function ProximityTouch(q, now)
  local yards = Settings().ActiveProximityYards or 100
  if yards <= 0 then return end
  if q.diffuseWork then return end          -- spawns everywhere: nearness proves nothing (see WorkZonesFor)
  local Location, Position = NS.Location, NS.Position
  if not (Location and Location.IsAvailable() and Position and Position.Current()) then return end
  for _, o in ipairs(q.objectives) do
    if o.have < o.need then
      local spawns = Location.SpawnsForObjective(q, o)
      if spawns and #spawns > 0 then
        local d = Position.DistancesTo(spawns)[1]
        if d and d <= yards then Touch(q.questID, now); return end
      end
    end
  end
end

-- Objective-less errand quests (owner 2026-11-22, Mulgore: 755 "Rites of the Earthmother"). Era's
-- "go talk to X" quests carry NO leaderboard line in the log and are NOT flagged complete on accept
-- (Forever's equivalents show a "Speak with X" objective, or are complete at once). The views draw
-- per objective, so such a quest categorised fine (nearby) but rendered nothing. Give it the one
-- objective the game left out: a "talk" objective named for the finisher (QuestieDB) or the title.
-- Location.SpawnsForObjective maps type "talk" to the finisher's spawns, so the spark/proximity work.
local function SynthesiseTalkObjective(q)
  if #q.objectives > 0 or q.isComplete then return end
  local Location = NS.Location
  local f = Location and Location.IsAvailable() and Location.FinisherFor(q.questID)
  local name = f and f.source and f.source.name
  name = name and ("Speak with " .. name) or q.title
  q.objectives[1] = { index = 1, text = name, name = name, type = "talk", have = 0, need = 1, done = false, counted = false, synthetic = true }
end

-- Build VQT_Model_Snapshot:
--   { quests = { VQT_Quest + rank + category + recent }, byCategory = { turnin = {...}, active = {...}, nearby = {...}, other = {...} },
--     turninPlaces = { { place, quests } ... }, otherZones = { { zone, quests } ... }, zone = string, now = number }
function Model.Build()
  local now = GetTime()
  local zone = Client.CurrentZoneName() or ""
  local quests = Client.Quests() or {}
  for _, q in ipairs(quests) do SynthesiseTalkObjective(q) end
  local changes = DiffCounts(quests, now)

  local snap = { quests = {}, byCategory = { turnin = {}, turnin_card = {}, active = {}, nearby = {}, other = {}, other_card = {} }, turninPlaces = {}, otherZones = {}, zone = zone, now = now, changes = changes }
  for _, q in ipairs(quests) do
    if not focusSet or focusSet[q.questID] then
      q.rank = Rank(q.questID)
      -- Timed quest with a live clock (SPEC-VQT-TimedQuests): pinned to a card by Categorise, sorted
      -- first, never auto-untracked. Complete quests keep the clock (most timed quests are "deliver
      -- before it expires": complete on accept). A failed timed quest is an ordinary quest again.
      q.timerRunning = q.timerRemainingSeconds ~= nil and not q.isFailed
      q.workZones = Model.WorkZonesFor(q)             -- zone names of the remaining work (1..n)
      if not q.isComplete then ProximityTouch(q, now) end   -- standing among the work is activity
      -- a drop landed within the active window (DiffCounts stamps recentUnits): the one form of
      -- activity a diffuse-work quest is allowed to take the block for
      q.hasRecentUnits = Model.HasRecentUnits(q.questID, now)
      if q.isComplete then q.turninPlace, q.turninZone, q.turninName, q.turninSpawn = Model.PlaceFor(q) end   -- before Categorise: the card is in-zone only
      q.category = Categorise(q, now, zone)
      -- Tracked == active, the other direction: a quest that just left active (or the hand-in card)
      -- is untracked in the stock log when "Auto-untrack inactive quests" is on. Only on the
      -- transition, so a player re-tracking it by hand is honoured (that re-track is a Touch above).
      if Settings().AutoUntrackInactive ~= false and q.isWatched and not q.timerRunning then
        local was = lastCategory[q.questID]
        local nowActive = q.category == "active" or q.category == "turnin_card"
        if (was == "active" or was == "turnin_card") and not nowActive then
          if Client.SetWatched(q.questID, false) then q.isWatched = false; wasWatched[q.questID] = false end
        end
      end
      lastCategory[q.questID] = q.category
      q.lastActivityAt = lastActivityAt[q.questID]
      q.recent = recentUnits[q.questID]
      q.arrivedAt = turninArrivedAt[q.questID]       -- when it landed on the turn-in line (nil until then)
      -- (turninPlace / turninZone set above, before Categorise)
      snap.quests[#snap.quests + 1] = q
      local bucket = snap.byCategory[q.category]
      bucket[#bucket + 1] = q
    end
  end
  for _, bucket in pairs(snap.byCategory) do
    table.sort(bucket, function(a, b) return a.rank < b.rank end)
  end
  -- Timed quests first in the block area (SPEC-VQT-TimedQuests decision 4): a running clock is the one
  -- legitimate reason to jump the append-only slot order. Rank order within each group.
  table.sort(snap.byCategory.active, function(a, b)
    local ta, tb = a.timerRunning and 1 or 0, b.timerRunning and 1 or 0
    if ta ~= tb then return ta > tb end
    return a.rank < b.rank
  end)

  -- group turn-ins by place (M1: header zone), other-zone by zone; groups keep first-seen order
  local function Group(list, keyFn, out, keyName)
    local idx = {}
    for _, q in ipairs(list) do
      local key = keyFn(q) or "?"
      local g = idx[key]
      if not g then g = { [keyName] = key, quests = {} }; idx[key] = g; out[#out + 1] = g end
      g.quests[#g.quests + 1] = q
    end
  end
  Group(snap.byCategory.turnin, function(q) return q.turninPlace end, snap.turninPlaces, "place")
  -- Other-zone lines key on where the REMAINING WORK is (QuestieDB spawns), not the log header:
  -- 399 is filed under Stormwind in the log but its compass is in Westfall -> "+1 in Westfall".
  -- other_card quests join the SAME zone group (they count in "+N") and the view draws their block
  -- under the line: g.quests is every quest in the zone, g.cards the ones still in grace.
  local function OtherZoneKey(q) return (q.isComplete and q.turninZone) or q.workZones[1] or q.zoneName end
  -- ONE grouping pass over both buckets, in rank order, so a grace card joins its zone's existing
  -- line ("+3 in The Hall of Thanes" with the card under it) instead of a second line of the same name.
  local otherAll = {}
  for _, q in ipairs(snap.byCategory.other) do otherAll[#otherAll + 1] = q end
  for _, q in ipairs(snap.byCategory.other_card) do otherAll[#otherAll + 1] = q end
  table.sort(otherAll, function(a, b) return a.rank < b.rank end)
  Group(otherAll, OtherZoneKey, snap.otherZones, "zone")
  for _, g in ipairs(snap.otherZones) do g.cards = {}; for _, q in ipairs(g.quests) do if q.category == "other_card" then g.cards[#g.cards + 1] = q end end end

  -- Arrival watch (owner 2026-11-22): every in-zone hand-in card's finisher spawn is a Position watch
  -- point, so crossing its radius -- in or out -- forces a rebuild even on a sub-15 yd move. Without
  -- it, walking back to the NPC by a short path never re-lit the card.
  if NS.Position and NS.Position.SetWatchPoints then
    local pts = {}
    local r = (NS.Blocks and NS.Blocks.HandInArriveYards and NS.Blocks.HandInArriveYards()) or 25
    for _, q in ipairs(snap.byCategory.turnin_card) do
      local s = q.turninSpawn
      if s then pts[#pts + 1] = { x = s.x, y = s.y, instanceID = s.instanceID, radius = r } end
    end
    NS.Position.SetWatchPoints(pts)
  end

  current = snap
  SaveState()
  for _, fn in ipairs(listeners) do
    local ok, err = pcall(fn, snap, changes)
    if not ok then Util.Raise("model listener (panel render)", err) end
  end
  return snap
end

-- Guarded build. Build used to run bare from a C_Timer callback: one error anywhere inside left
-- \u0060current\u0060 at the previous snapshot and (Lua errors off by default) said nothing -- the panel sat on
-- a log state from several quests ago while turn-ins, accepts and track toggles all "did nothing"
-- (owner 2026-11-21, Dun Morogh: cards for two quests no longer in the log, none for two that were).
-- Now: the error is printed every time, kept for /vqt status, and the next event retries.
Model.lastError = nil
Model.buildCount = 0
local function SafeBuild()
  local ok, res = pcall(Model.Build)
  if ok then Model.buildCount = Model.buildCount + 1; return res end
  Model.lastError = string.format("%s  (at %s)", tostring(res), date("%H:%M:%S"))
  -- a real error (BugGrabber catches it), not a chat line; the panel stays on the last snapshot
  Util.Raise("model rebuild failed, panel STALE until the next event succeeds", res)
  return current
end

function Model.Current() return current or SafeBuild() end

function Model.MarkDirty(reason)
  Util.NextFrameOnce(dirtyState, "rebuild", SafeBuild)
end

function Model.Status()
  local age = current and string.format("%.0fs old", GetTime() - current.now) or "no snapshot"
  return string.format("model: %d builds, snapshot %s%s", Model.buildCount, age, Model.lastError and ("  LAST ERROR: " .. Model.lastError) or "")
end

-- Timer-driven re-categorisation: a quest ages out of "active" with no event. Called by a ticker.
function Model.Tick()
  if not current then return end
  local now = GetTime()
  local window = Settings().ActiveWindowSeconds or 300
  for _, q in ipairs(current.byCategory.active) do
    local at = lastActivityAt[q.questID]
    if not at or (now - at) >= window then Model.MarkDirty("aged"); return end
  end
end

-- Promote a quest to active for one activity window. A player gesture (left-click on a nearby row,
-- or /vqt touch <id>) and the same Touch a kill / loot / track uses, so it ages out on the same clock.
-- Honours the in-zone rule through Categorise: an out-of-zone quest stays under its zone line.
function Model.TouchQuest(questID) Touch(questID, GetTime()); Model.MarkDirty("touch") end

-- Dismiss: the player clicked a hand-in card's body. End its active window now so the next build
-- drops it from the card onto the turn-in line (with the arrival flash). Clearing lastActivityAt is
-- half of it; a TRACKED in-zone hand-in holds its card regardless, so the dismiss also untracks it
-- (the stock log's checkbox clears too). Re-ticking it in the log brings the card back.
function Model.DismissQuest(questID)
  lastActivityAt[questID] = nil
  if Client.SetWatched(questID, false) then wasWatched[questID] = false end
  Model.MarkDirty("dismiss")
end

function Model.Dump()
  local s = Model.Current()
  Util.DumpHeader("/vqt dump")
  Util.Print("zone %s | %d quests | turnin %d, active %d, nearby %d, other %d%s", s.zone, #s.quests,
    #s.byCategory.turnin, #s.byCategory.active, #s.byCategory.nearby, #s.byCategory.other, focusSet and " | FOCUS" or "")
  for _, q in ipairs(s.quests) do
    local now = GetTime()
    local act = lastActivityAt[q.questID]; local gr = graceStartAt[q.questID]
    local ages = string.format(" act=%s grace=%s", act and string.format("%.0fs", now - act) or "-", gr and string.format("%.0fs", now - gr) or "-")
    if q.timerRemainingSeconds then ages = ages .. string.format(" timer=%.0fs%s", q.timerRemainingSeconds - (now - (q.timerSampledAt or now)), q.timerTotalSeconds and ("/" .. q.timerTotalSeconds) or "") end
    print(string.format("  [%s] %d %s (L%d)%s%s zone=%s%s", q.category, q.questID, q.title, q.level,
      q.isComplete and " COMPLETE" or (q.isFailed and " FAILED" or ""), q.isWatched and " watched" or "", tostring(q.zoneName) .. " work=" .. table.concat(q.workZones or {}, "/") .. (q.turninPlace and (" turnin=" .. q.turninPlace) or ""), ages))
    for _, o in ipairs(q.objectives) do
      print(string.format("      %d. %s  %d/%d %s%s", o.index, o.name, o.have, o.need, o.type, o.done and " done" or ""))
    end
  end
  Util.DumpFooter("/vqt dump")
end