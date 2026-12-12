--[[
  Hatsune Miku auto-circle (Matcha, external / no hooks)

  Game logic - two minigames with identical rules:
    HUD.KeysFrame.MikuOsu1 (MikuCheck) and HUD.MikuFrame.MikuOsu (MikuCheck2)
    * Two labels spawn in KeysFrame at the same spot:
        - circle: TextLabel child shows the key (e.g. "1")
        - ring:   shrinks linearly until it reaches its final size
    * After the ring finishes shrinking, a short hit window opens.
      Pressing up to 0.06s before the ring finishes also counts.

  How this script works with Matcha's limits:
    * Only AbsolutePosition and label Text are read (AbsoluteSize reads 0).
    * A ring's corner slides toward its circle's corner as it shrinks; the
      "gap" between them tells how close the ring is to finishing.
    * Per spot, it counts rings ~3px from finishing and presses once per ring.
    * The child list is read two ways and Name is not trusted (see v10 notes).
    * Logs to <matcha workspace>/miku_ac_log_<version>.txt
]]

local VERSION   = "v24"

-- Only one copy may run: starting a new copy makes older v6+ copies stop.
-- (Older copies would otherwise press keys too, causing early presses = misses.)
local G = (type(getgenv) == "function" and getgenv()) or _G
local RUN_ID = tostring(type(tick) == "function" and tick() or 0) .. "-" .. tostring(math.random(1, 1e9))
G.MikuACRunId = RUN_ID
local function stillCurrent() return G.MikuACRunId == RUN_ID end

local LEAD_TIME = 0.01  -- press this long before the ring finishes. Pressing right at the end is
                        -- safest: the hit window is open then, and Matcha's reads lag the game a bit
local HOLD_TIME = 0.03  -- how long the key is held down
local DEBUG     = true  -- print what the script sees to the console

-------------------------------------------------------------------------------
-- Safe helpers (anything Matcha doesn't support just returns nil)
-------------------------------------------------------------------------------
-- Log goes to the console AND to <matcha workspace>/miku_ac_log.txt
local LOG_FILE = "miku_ac_log_v17.txt" -- new name so old still-running copies can't overwrite it
local logLines = {}
local logDirty = false

local function log(...)
    if not DEBUG then return end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    local line = table.concat(parts, " ")
    print("[MikuAC] " .. line)
    if #logLines < 6000 then
        table.insert(logLines, line)
        logDirty = true
    end
end

-- append only the new lines when Matcha has appendfile (cheap); otherwise
-- rewrite the whole file
local flushedUpTo = 0
local logStarted = false
local function flushLog()
    if not logDirty or type(writefile) ~= "function" then return end
    logDirty = false
    if type(appendfile) == "function" and logStarted then
        local chunk = {}
        for i = flushedUpTo + 1, #logLines do chunk[#chunk + 1] = logLines[i] end
        if #chunk > 0 then
            pcall(appendfile, LOG_FILE, "\n" .. table.concat(chunk, "\n"))
        end
    else
        pcall(writefile, LOG_FILE, table.concat(logLines, "\n"))
        logStarted = true
    end
    flushedUpTo = #logLines
end

local clock = (type(tick) == "function" and tick) or (type(os) == "table" and os.clock) or function() return 0 end
local wait_ = (task and task.wait) or wait
local spawn_ = (task and task.spawn) or spawn or function(f, ...) f(...) end

local function get(obj, prop)
    local ok, v = pcall(function() return obj[prop] end)
    if ok then return v end
    return nil
end

local function xy(v)
    if v == nil then return nil end
    local x = get(v, "X") or get(v, "x")
    local y = get(v, "Y") or get(v, "y")
    if type(x) == "number" and type(y) == "number" then return x, y end
    return nil
end

local function child(obj, name)
    local ok, c = pcall(function() return obj:FindFirstChild(name) end)
    return ok and c or nil
end

local function children(obj)
    local ok, list = pcall(function() return obj:GetChildren() end)
    return ok and list or {}
end

-------------------------------------------------------------------------------
-- Keys: label text -> Windows virtual-key code
-------------------------------------------------------------------------------
local VK_SPECIAL = {
    SPACE = 0x20, SHIFT = 0x10, CTRL = 0x11, TAB = 0x09,
    UP = 0x26, DOWN = 0x28, LEFT = 0x25, RIGHT = 0x27,
}

local function labelToVK(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("%s+", ""):upper()
    if VK_SPECIAL[text] then return VK_SPECIAL[text] end
    if #text == 1 then
        local b = string.byte(text)
        if (b >= 65 and b <= 90) or (b >= 48 and b <= 57) then return b end
    end
    return nil
end

local hits = 0
local function tap(vk)
    hits = hits + 1
    local ok1, e1 = pcall(keypress, vk)
    wait_(HOLD_TIME)
    local ok2, e2 = pcall(keyrelease, vk)
    log("press", string.format("0x%X", vk), "keypress:", ok1, e1, "keyrelease:", ok2, e2)
end

-------------------------------------------------------------------------------
-- Find the minigame frames
-------------------------------------------------------------------------------
local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

local function findHud()
    local pg = child(LocalPlayer, "PlayerGui")
    return pg and child(pg, "HUD")
end

local function findFrame(hud, name)
    return hud and child(hud, name)
end

-------------------------------------------------------------------------------
-- Ring tracking
-------------------------------------------------------------------------------
--[[
  Matcha reads AbsoluteSize as 0, and returns a fresh object every read,
  so we can't track instances or sizes. What does work is AbsolutePosition.

  Ring and circle share the same center, so as the ring shrinks its top-left
  corner slides toward the circle's top-left corner. "gap" = how far the
  ring's corner still is from the circle's corner. It shrinks linearly and
  hits ~0 when the ring reaches the circle -> that's when we press.

  State is keyed by the circle's screen position + label (stable per note).
]]
local tracked = {}   -- [key] = { startGap, startT, gap, t, changed, done }

-- From the log: rings start ~81px from the circle corner and STOP at ~8.3px
-- (the ring ends slightly bigger than the circle). That end gap is ~10% of the
-- template gap (Circle vs Ring templates in KeysFrame), so we scale it per
-- screen resolution instead of hardcoding pixels.
local S  -- state of the frame being processed (declared here so every function below sees it)
local END_RATIO = 8.29 / 82.92
local DEFAULT_END_GAP = 8.29

-- End gap from the hidden templates (works for KeysFrame: template gap ~83px).
-- Returns nil if the templates don't give a usable gap.
function templateEndGap(kf)
    local c = child(kf, "Circle")
    local r = child(kf, "Ring")
    local cx = c and xy(get(c, "AbsolutePosition"))
    local rx = r and xy(get(r, "AbsolutePosition"))
    if cx and rx and cx - rx > 10 then
        return (cx - rx) * END_RATIO
    end
    return nil
end

-- End gap for the current frame (S). Rings always start at the template
-- size, so the biggest ring gap seen in this frame is the start gap; the end
-- gap is ~10% of it (both minigames tween the ring from 0.5 to 0.32 around a
-- 0.3 circle). Used when the templates don't give a gap (e.g. MikuFrame).
-- v15: Matcha sometimes reads the templates as 0,0. Remember the last good
-- template reading per frame name and fall back to it.
local goodTemplateGap = {}
local function endGapFor(kf)
    local g = templateEndGap(kf)
    if g then
        goodTemplateGap[S.name] = g
        return g
    end
    if goodTemplateGap[S.name] then return goodTemplateGap[S.name] end
    for _, v in pairs(goodTemplateGap) do return v end -- other frame: same ring geometry
    if S.maxGap and S.maxGap > 20 then return S.maxGap * END_RATIO end
    return DEFAULT_END_GAP
end

local ringPropsLogged = false

-- Tengen Uzui's "String Performance: Rhythm" uses the same KeysFrame, but
-- its ring keeps shrinking past the circle: in the log (Dec 12) a ring
-- started 81px out and stopped 13px INSIDE the circle (-13), where Miku's
-- stops 8px outside. Pressing at Miku's end point was ~0.15s early.
local TENGEN_END_RATIO = -13 / 81
local TENGEN_HIT_GAP = 0 -- press when the ring reaches the circle's edge
local TENGEN_PREDICT = false -- v21's speed prediction (pressed too early)
local function playingTengen(objs)
    -- 1) Tengen's frame also holds its instructions ("Press the correct
    --    key...", the XBOX key list) as plain labels; Miku's has only the
    --    note images. v19 checked their ClassName, which Matcha didn't give,
    --    so the Dec 12 log never switched to Tengen: check Name too.
    local labels = 0
    for _, o in ipairs(objs) do
        if o.class == "TextLabel" or o.name == "TextLabel" then labels = labels + 1 end
    end
    if labels > 0 then return true, "labels=" .. labels end
    -- 2) the character (GetAttribute returns nil on some accounts in Matcha)
    local ok, name = pcall(function()
        local ch = LocalPlayer.Character
        return ch and (ch:GetAttribute("LastLoadedChar") or ch:GetAttribute("SpawnChar"))
    end)
    if ok and type(name) == "string" and name:lower():find("tengen", 1, true) then return true, "char=" .. name end
    return false, "char=" .. tostring(ok and name)
end

-- press when the ring is this far from its end position, as a fraction of the
-- template gap. Rings move ~300px/s on a 1080p screen (~3.6 template gaps/s),
-- so 9px of ~83px = ~0.03s before the end. The game accepts up to 0.06s
-- early, and Matcha's reads lag the game a little, so this lands safely even
-- when a frame is slow (v11 frames were up to ~65ms apart).
local FIRE_EXTRA_RATIO = 9 / 82.92
--[[
  Miku's kit has TWO timing minigames with identical rules:
    KeysFrame  (HUD.KeysFrame.MikuOsu1, answers MikuCheck)
    MikuFrame  (HUD.MikuFrame.MikuOsu,  answers MikuCheck2) - centered frame
  Each frame gets its own state (its own spots, presses and HUD-scan window).
  S always points at the state of the frame being processed.
]]
local FRAME_NAMES = { "KeysFrame", "MikuFrame" }
local states = {}
local function newState(name)
    return {
        name = name,
        pressed = {},         -- [spotKey] = { pressed, lowSince, seen }
        routeCounts = { kf = 0, dot = 0, hud = 0 },
        hudRange = nil,       -- {first, last} index of this frame's children in HUD:GetDescendants()
        hudTick = 0,
        lastRangeLog = nil,
        lastTrace = 0,
        lastNonEmpty = 0,
        seen = false,
    }
end
for _, n in ipairs(FRAME_NAMES) do states[n] = newState(n) end
S = states.KeysFrame

-- log a MISS once per failed circle (the game sets its label to ":(")
local resultLogged = {}
local misses = 0
function noteResult(px, py, what)
    local k = tostring(math.floor(px / 80)) -- falling circles drift down, so bucket by x only
    local now_ = clock()
    if resultLogged[k] and now_ - resultLogged[k] < 1.5 then return end
    resultLogged[k] = now_
    misses = misses + 1
    log(what, "at", math.floor(px), math.floor(py))
end

-------------------------------------------------------------------------------
-- Reading KeysFrame (v10)
--
-- The v9.1 trace showed that after the first wave of notes, Matcha sometimes
-- doesn't show NEW circles for 0.4-1s while still showing old ones vanish.
-- The missed notes spawned and failed inside those blind spots. The most
-- likely cause is Matcha caching the Name of recycled objects, so a new
-- circle can come back named like a destroyed object and the old
-- `Name == "Img"` filter dropped it.
--
-- So v10 does NOT filter on Name: every child with an on-screen position
-- counts (sounds/scripts have none), except the two hidden templates. And
-- the child list is read two ways (GetChildren and GetDescendants); whichever
-- one sees more objects is used, so one stale list can't blind the script.
-------------------------------------------------------------------------------
local function labelOf(obj)
    local lbl = child(obj, "TextLabel")
    if lbl then return true, get(lbl, "Text") end
    for _, ch in ipairs(children(obj)) do
        if get(ch, "ClassName") == "TextLabel" then return true, get(ch, "Text") end
    end
    return false, nil
end

local function readObjects(list, viaDescendants)
    local out = {}
    for _, obj in ipairs(list) do
        local name = get(obj, "Name")
        if name ~= "Circle" and name ~= "Ring" then -- skip the hidden templates
            local direct = true
            if viaDescendants then
                -- descendants include the circles' TextLabels: keep only
                -- direct children of KeysFrame
                local p = get(obj, "Parent")
                direct = p ~= nil and get(p, "Name") == S.name
            end
            if direct then
                local px, py = xy(get(obj, "AbsolutePosition"))
                if px and not (px < 5 and py < 5) then -- 0,0 = Matcha misread
                    local isCircle, txt = labelOf(obj)
                    out[#out + 1] = { x = px, y = py, circle = isCircle, text = txt, name = name,
                        class = get(obj, "ClassName") }
                end
            end
        end
    end
    return out
end

--[[
  v11: the v10 trace showed GetChildren AND GetDescendants of KeysFrame go
  stale together: removals show up, but new circles stay invisible for ~1s
  (until the list empties). So Matcha caches KeysFrame's child list.

  v11 reads the circles through several other routes and uses whichever
  sees the most objects:
    kf     - KeysFrame:GetChildren()              (the cached one)
    dot    - Players.LocalPlayer.PlayerGui.HUD.KeysFrame via plain indexing
    hud    - HUD:GetDescendants(), keeping KeysFrame's children (every 3rd frame)
    ffc    - KeysFrame:FindFirstChild("Img") chain is probed for the trace only
  The trace logs each route's count so the next log shows which one is fresh.
]]





local function kfByDot()
    local ok, k = pcall(function()
        return game:GetService("Players").LocalPlayer.PlayerGui.HUD[S.name]
    end)
    return ok and k or nil
end

-- HUD:GetDescendants() is fetched once per loop and shared by both frames
local loopId = 0
local descCache = { id = -1, list = nil, ms = 0 }
local function hudDescendants(hud)
    if descCache.id ~= loopId then
        local t0 = clock()
        local ok, desc = pcall(function() return hud:GetDescendants() end)
        descCache.id = loopId
        descCache.list = (ok and type(desc) == "table") and desc or nil
        descCache.ms = math.floor((clock() - t0) * 1000)
    end
    return descCache.list
end

local function readKeysFrame(kf)
    local best = readObjects(children(kf), false)
    S.routeCounts.kf = #best

    local kd = kfByDot()
    if kd then
        local d = readObjects(children(kd), false)
        S.routeCounts.dot = #d
        if #d > #best then best = d end
    end

    -- HUD:GetDescendants() is the route that stays fresh (v11 log). Fetching
    -- the list is cheap (~5ms); checking every entry's Parent is what cost
    -- ~50ms. v12 assumed tree order (KeysFrame's children right after it) and
    -- found nothing, so Matcha's order is different. v13: a full check every
    -- 8th frame records WHERE KeysFrame's children sit in the list; the other
    -- frames only check a window around that range.
    local hud = get(kf, "Parent")
    local desc = hud and hudDescendants(hud)
    local t1 = clock()
    if desc then
        S.hudTick = S.hudTick + 1
        local lo, hi, full
        if S.hudRange and S.hudTick % 8 ~= 0 then
            lo = math.max(1, S.hudRange[1] - 12)
            hi = math.min(#desc, S.hudRange[2] + 40)
        else
            lo, hi, full = 1, #desc, true
        end
        local slice, first, last = {}, nil, nil
        for i = lo, hi do
            local p = get(desc[i], "Parent")
            if p and get(p, "Name") == S.name then
                slice[#slice + 1] = desc[i]
                first = first or i
                last = i
            end
        end
        if first then
            S.hudRange = { first, last }
        elseif full then
            S.hudRange = nil
        end
        if full and DEBUG then
            local key = tostring(first) .. "-" .. tostring(last) .. "/" .. #desc
            if key ~= S.lastRangeLog then
                S.lastRangeLog = key
                log("hud full scan:", S.name, "children at", key)
            end
        end
        local h = readObjects(slice, false)
        S.routeCounts.hud = #h
        if #h > #best then best = h end
    end
    S.routeCounts.hudMs = descCache.ms .. "+" .. math.floor((clock() - t1) * 1000)

    return best, S.routeCounts.kf, S.routeCounts.dot
end

-- Trace every ~40ms: what Matcha sees (and from which list), including
-- frames where it sees nothing, so blind spots are visible in the log.
local function trace(objs, nChildren, nDesc)
    local t = clock()
    if t - S.lastTrace < 0.04 then return end
    S.lastTrace = t
    -- log empty frames only within 3s of seeing something (shows blind spots
    -- during a round without spamming the log between rounds)
    if #objs > 0 then S.lastNonEmpty = t
    elseif t - S.lastNonEmpty > 3 then return end
    local parts = {}
    for _, o in ipairs(objs) do
        if o.circle then
            parts[#parts + 1] = string.format("C(%d,%d,'%s',%s)", math.floor(o.x), math.floor(o.y),
                tostring(o.text), tostring(o.name))
        else
            parts[#parts + 1] = string.format("R(%d,%d,%s)", math.floor(o.x), math.floor(o.y), tostring(o.name))
        end
    end
    -- probe FindFirstChild("Img") too: which object does it return?
    local ffcInfo = "nil"
    local kd = kfByDot()
    local f = kd and child(kd, "Img")
    if f then
        local fx, fy = xy(get(f, "AbsolutePosition"))
        ffcInfo = string.format("%s,%s", tostring(fx and math.floor(fx)), tostring(fy and math.floor(fy)))
    end
    log(string.format("%.3f T %s kf=%d dot=%d hud=%d(%sms) ffc=%s used=%d %s", t, S.name, S.routeCounts.kf, S.routeCounts.dot,
        S.routeCounts.hud, tostring(S.routeCounts.hudMs), ffcInfo, #objs, table.concat(parts, " ")))
end

local function step(kf)
    local objs, nChildren, nDesc = readKeysFrame(kf)
    trace(objs, nChildren, nDesc)
    local circles, rings = {}, {}
    local endGap = endGapFor(kf)
    local startGap = endGap / END_RATIO
    local tengen, why = playingTengen(objs)
    -- v24: the menu has separate Auto Miku / Auto Tengen toggles. A flag
    -- left nil (loaded on its own) means on.
    if (tengen and G.AutoTengenOn == false) or (not tengen and G.AutoMikuOn == false) then return end
    if tengen then endGap = startGap * TENGEN_END_RATIO end
    if S.modeLogged ~= tengen then
        S.modeLogged = tengen
        log("minigame", tengen and "Tengen" or "Miku", "end gap", endGap, why)
    end

    for _, o in ipairs(objs) do
        if o.circle then
            -- Matcha returns "failed to fetch text" for an empty label (= already hit)
            if type(o.text) == "string" and labelToVK(o.text) then
                table.insert(circles, { x = o.x, y = o.y, text = o.text })
            elseif o.text == ":(" then
                noteResult(o.x, o.y, "MISS")
            end
        elseif o.class ~= "TextLabel" and o.name ~= "TextLabel" then
            table.insert(rings, { x = o.x, y = o.y })
        end
    end

    --[[
      v9: counting instead of tracking.
      Matcha can't tell us which object is which between reads, and notes
      reuse the same spots and overlap, so per-note tracking kept breaking.

      Instead, every frame, per spot: count the rings that are in the
      "finishing zone" (gap within a few px of the end gap). Each such ring
      needs exactly one press. Keep a count of presses for rings still in
      the zone; when a ring leaves the zone (judged: it pops bigger, falls
      away or disappears) the count drops with it. If there are more rings
      in the zone than presses, press once.
    ]]
    local fireGap = endGap + FIRE_EXTRA_RATIO * startGap -- ~3px before the end
    -- Tengen (v21): the v20 log showed hits when the key went in as the ring
    -- reached the circle's edge (gap ~0); presses at the ring's end (-13) or
    -- earlier mostly didn't pop the circle. Aim at the edge.
    -- v21 aimed at the edge (0) with speed prediction: the ring speeds up as
    -- it closes, so it pressed ~30px early and 0 of 6 circles popped. v22 is
    -- back to v20's point (7 of 12 popped) and logs every press's result.
    -- v23: the v22 results: every press after the ring had STOPPED (gap -13)
    -- popped (9 of 9); presses while it was still closing (-6 to -8) popped
    -- 2 of 5. So Tengen's window opens when the ring stops: wait for that.
    if tengen then fireGap = endGap + 2.5 end

    local spots = {}  -- [spotKey] = { text, zone = count }
    local function spotOf(c)
        return string.format("%d|%d", math.floor(c.x + 0.5), math.floor(c.y + 0.5))
    end
    for _, c in ipairs(circles) do
        local k = spotOf(c)
        spots[k] = spots[k] or { text = c.text, zone = 0, x = c.x, y = c.y }
    end

    for _, r in ipairs(rings) do
        -- pair the ring with the spot it's centered on (corner up-left, dx≈dy)
        local bestK, bestG
        for k, s in pairs(spots) do
            local dx, dy = s.x - r.x, s.y - r.y
            local lowest = math.min(-3, endGap - 4)
            if dx > lowest and dy > lowest and math.abs(dx - dy) < 6 then
                local g = math.max(dx, dy)
                if not bestG or g < bestG then bestK, bestG = k, g end
            end
        end
        if bestK then
            -- calibration for frames without usable templates: the biggest
            -- gap seen is a ring at its starting size
            -- real start gaps are ~80px at 1080p; 452px in the v14 log was a
            -- pairing glitch, so only accept plausible values
            if bestG > (S.maxGap or 0) and bestG < 160 then
                if not S.maxGap or bestG > S.maxGap * 1.05 then
                    log("calibrate", S.name, "start gap", bestG, "-> endGap", bestG * END_RATIO)
                end
                S.maxGap = bestG
            end
            spots[bestK].gap = math.min(spots[bestK].gap or 1e9, bestG)
            if bestG >= endGap - 2 and bestG <= fireGap then
                spots[bestK].zone = spots[bestK].zone + 1
            end
        end
    end

    local t = clock()
    if tengen and TENGEN_PREDICT then
        -- Reads come ~50-90ms apart and the ring moves ~330px/s, so it jumps
        -- ~15-30px between reads and often skipped the whole press zone (the
        -- v20 log pressed anywhere from +11 to -13). Predict instead: from
        -- the ring's speed, if it will reach the edge before the next read,
        -- wait for that moment and press then.
        local frameDt = S.lastStepT and math.min(math.max(t - S.lastStepT, 0.02), 0.12) or 0.06
        S.ringPrev = S.ringPrev or {}
        for k, sp in pairs(spots) do
            local g = sp.gap
            local prev = S.ringPrev[k]
            if g and g < 1e8 then
                local speed = startGap * 3.6
                if prev and t > prev.t and prev.g > g then
                    local v = (prev.g - g) / (t - prev.t)
                    if v > 80 and v < 2000 then speed = v end
                end
                S.ringPrev[k] = { g = g, t = t }
                S.predFired = S.predFired or {}
                local recent = S.predFired[k] and t - S.predFired[k] < 0.4
                if sp.zone == 0 and g > fireGap and not recent then
                    local eta = (g - TENGEN_HIT_GAP) / speed - LEAD_TIME
                    if eta < frameDt * 1.1 then
                        local untilT = t + math.max(eta, 0)
                        while clock() < untilT do end
                        sp.zone = 1
                        S.predFired[k] = t
                        log(string.format("%.3f", clock()), "predict", k, "gap", g, "speed", math.floor(speed), "waited", math.max(eta, 0))
                    end
                end
            end
        end
        for k, v in pairs(S.ringPrev) do
            if t - v.t > 0.3 then S.ringPrev[k] = nil end
        end
    end
    S.lastStepT = t
    for k, s in pairs(spots) do
        local st = S.pressed[k]
        if not st then
            st = { pressed = 0, lowSince = nil, seen = t }
            S.pressed[k] = st
        end
        st.seen = t

        -- a ring left the zone (was judged): lower the count, but only if it
        -- stays lower for 60ms, so a one-frame misread can't cause a re-press
        if s.zone < st.pressed then
            st.lowSince = st.lowSince or t
            if t - st.lowSince >= 0.06 then
                st.pressed = s.zone
                st.lowSince = nil
            end
        else
            st.lowSince = nil
        end

        if s.zone > st.pressed then
            local vk = labelToVK(s.text)
            log(string.format("%.3f", t), "fire", S.name, s.text, "spot", k, "inZone", s.zone, "alreadyPressed", st.pressed)
            if vk then tap(vk) end
            st.pressed = st.pressed + 1
            if tengen then
                S.results = S.results or {}
                S.results[#S.results + 1] = { x = s.x, y = s.y, key = s.text, gap = s.gap, t = t }
            end
        end
    end

    -- Tengen: judge each press from what its circle does next. A hit makes
    -- the circle pop (it grows, so its corner moves up-left); otherwise it
    -- stays put, and if the letter is still on it the press didn't count.
    if S.results then
        for i = #S.results, 1, -1 do
            local r = S.results[i]
            local verdict
            for _, o in ipairs(objs) do
                if o.circle and math.abs(o.x - r.x) < 30 and math.abs(o.y - r.y) < 30 then
                    if r.x - o.x >= 4 and r.y - o.y >= 4 then verdict = "POP"
                    elseif t - r.t > 0.25 then
                        verdict = (type(o.text) == "string" and labelToVK(o.text)) and "NOT-REGISTERED" or "NO-POP"
                    end
                end
            end
            if not verdict and t - r.t > 0.6 then verdict = "GONE" end
            if verdict then
                log("result", verdict, r.key, "pressed at gap", r.gap and string.format("%.1f", r.gap) or "?")
                table.remove(S.results, i)
            end
        end
    end

    -- spots gone for a while (no live circle): forget
    for k, st in pairs(S.pressed) do
        if t - st.seen > 0.3 then S.pressed[k] = nil end
    end
end

-------------------------------------------------------------------------------
-- On-screen indicator. Off by default; set SHOW_BAR = true (or
-- getgenv().MikuACShowBar = true before loading) to show it again.
-------------------------------------------------------------------------------
local SHOW_BAR = G.MikuACShowBar == true
local label
if SHOW_BAR then pcall(function()
    label = Drawing.new("Text")
    label.Size = 18
    label.Center = true
    label.Outline = true
    label.Visible = true
    label.Color = Color3.new(0.22, 0.77, 0.73)
end) end

local function updateIndicator(active)
    if not label then return end
    pcall(function()
        local w = 1920
        local cam = workspace.CurrentCamera
        local vx = xy(get(cam, "ViewportSize"))
        if vx then w = vx end
        label.Position = Vector2.new(w / 2, 8)
        local which = {}
        for _, n in ipairs(FRAME_NAMES) do
            if states[n].seen then which[#which + 1] = (n == "KeysFrame") and "circles" or "center" end
        end
        label.Text = string.format("Miku AutoCircle %s | %s | presses: %d | misses: %d", VERSION,
            active and ("ACTIVE: " .. table.concat(which, "+")) or "running", hits, misses)
    end)
end

-------------------------------------------------------------------------------
-- Main loop
-------------------------------------------------------------------------------
log("started", VERSION, "run", RUN_ID, "Drawing:", label ~= nil, "keypress:", type(keypress), "keyrelease:", type(keyrelease),
    "tick:", type(tick), "writefile:", type(writefile), "player:", LocalPlayer and get(LocalPlayer, "Name"))
flushLog()

local lastFlush = clock()
while stillCurrent() do
    if clock() - lastFlush > 1 then lastFlush = clock(); flushLog() end
    loopId = loopId + 1
    local hud = findHud()
    local anyActive = false

    for _, name in ipairs(FRAME_NAMES) do
        S = states[name]
        local frame = findFrame(hud, name)
        if (frame ~= nil) ~= S.seen then
            S.seen = frame ~= nil
            log(name, S.seen and "found" or "not found")
            if S.seen then
                -- log the templates once per appearance (helps check geometry)
                local c = child(frame, "Circle")
                local r = child(frame, "Ring")
                local cx, cy, rx, ry
                if c then cx, cy = xy(get(c, "AbsolutePosition")) end
                if r then rx, ry = xy(get(r, "AbsolutePosition")) end
                log("  templates", name, "circle", cx, cy, "ring", rx, ry, "templateEndGap", templateEndGap(frame))
            else
                -- frame closed: reset its state (keep the size calibration)
                local keep = S.maxGap
                states[name] = newState(name)
                states[name].maxGap = keep
                S = states[name]
            end
        end
        if frame then
            anyActive = true
            local ok, err = pcall(step, frame)
            if not ok then log("ERROR in step", name, err) end
        end
    end

    updateIndicator(anyActive)
    if anyActive then
        wait_()
    else
        wait_(0.05) -- idle: check often so the first circle of a move isn't missed
    end
end

-- a newer copy took over: stop quietly (don't overwrite its log)
print("[MikuAC] " .. VERSION .. " stopped: newer copy started")
if label then
    pcall(function() label.Visible = false end)
    pcall(function() label:Remove() end)
    pcall(function() label:Destroy() end)
end
