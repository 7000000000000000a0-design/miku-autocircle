--[[
  Hatsune Miku auto-circle (Matcha, external / no hooks)  v2

  Game logic (PlayerGui.HUD.KeysFrame.MikuOsu1, answers MikuCheck):
    * Two "Img" labels spawn in KeysFrame at the same spot:
        - circle: TextLabel child shows the key (e.g. "3")
        - ring:   shrinks linearly until it reaches its final size
    * After the ring finishes shrinking, a short hit window opens.
      Pressing up to 0.06s before the ring finishes also counts.

  v2: uses only AbsoluteSize / AbsolutePosition / Text / Name reads,
  presses when the ring is about to finish OR has stopped shrinking,
  and logs what it sees so problems show in the console.
]]

local VERSION   = "v9.1"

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
local LOG_FILE = "miku_ac_log_v9_trace.txt" -- new name so old still-running copies can't overwrite it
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

local function flushLog()
    if logDirty and type(writefile) == "function" then
        logDirty = false
        pcall(writefile, LOG_FILE, table.concat(logLines, "\n"))
    end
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
-- Find KeysFrame
-------------------------------------------------------------------------------
local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

local function findKeysFrame()
    local pg = child(LocalPlayer, "PlayerGui")
    local hud = pg and child(pg, "HUD")
    return hud and child(hud, "KeysFrame")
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
local END_RATIO = 8.29 / 82.92
local DEFAULT_END_GAP = 8.29

local function endGapFor(kf)
    local c = child(kf, "Circle")
    local r = child(kf, "Ring")
    local cx = c and xy(get(c, "AbsolutePosition"))
    local rx = r and xy(get(r, "AbsolutePosition"))
    if cx and rx and cx - rx > 10 then
        return (cx - rx) * END_RATIO
    end
    return DEFAULT_END_GAP
end

local ringPropsLogged = false

-- press when the ring is this far (as a fraction of the template gap, ~3px of
-- ~83px = ~0.01s at the game's ring speed) from its end position
local FIRE_EXTRA_RATIO = 3 / 82.92
local pressedInZone = {}  -- [spotKey] = presses for rings still in the finishing zone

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

-- Trace: every ~40ms, record every Img Matcha can see (position, label,
-- transparency) so we can see exactly what happens at a spot that misses.
local lastTrace = 0
local function trace(kf)
    local t = clock()
    if t - lastTrace < 0.04 then return end
    lastTrace = t
    local parts = {}
    for _, img in ipairs(children(kf)) do
        if get(img, "Name") == "Img" then
            local lbl = child(img, "TextLabel")
            local px, py = xy(get(img, "AbsolutePosition"))
            local tr = get(img, "ImageTransparency")
            local vis = get(img, "Visible")
            if lbl then
                table.insert(parts, string.format("C(%s,%s,'%s',tr=%s,v=%s)",
                    tostring(px and math.floor(px)), tostring(py and math.floor(py)),
                    tostring(get(lbl, "Text")), tostring(tr), tostring(vis)))
            else
                table.insert(parts, string.format("R(%s,%s,tr=%s,v=%s)",
                    tostring(px and math.floor(px)), tostring(py and math.floor(py)), tostring(tr), tostring(vis)))
            end
        end
    end
    if #parts > 0 then
        log(string.format("%.3f", t), "T", table.concat(parts, " "))
    end
end

local function step(kf)
    trace(kf)
    local circles, rings = {}, {}
    local endGap = endGapFor(kf)

    for _, img in ipairs(children(kf)) do
        if get(img, "Name") == "Img" then
            local lbl = child(img, "TextLabel")
            local txt = lbl and get(lbl, "Text")
            local px, py = xy(get(img, "AbsolutePosition"))
            if px then
                if lbl then
                    -- circle (has a TextLabel); skip finished ones. Matcha returns
                    -- "failed to fetch text" for an empty label (= already hit).
                    -- px/py near 0,0 = Matcha misread; ignore (it caused stray presses)
                    if px < 5 and py < 5 then
                        -- skip
                    elseif type(txt) == "string" and labelToVK(txt) then
                        table.insert(circles, { x = px, y = py, text = txt })
                    elseif txt == ":(" then
                        noteResult(px, py, "MISS")
                    end
                elseif not (px < 5 and py < 5) then
                    -- Old rings linger ~1.5s after being judged: a hit fades them
                    -- (ImageTransparency -> 1), a miss turns them red. Skip those,
                    -- or a new note at the same spot gets paired with the old ring.
                    local tr = get(img, "ImageTransparency")
                    local col = get(img, "ImageColor3")
                    local cr = col and get(col, "R")
                    local cg = col and get(col, "G")
                    local fading = type(tr) == "number" and tr > 0.05
                    local red = type(cr) == "number" and type(cg) == "number" and cr > 0.9 and cg < 0.3
                    if not fading and not red then
                        table.insert(rings, { x = px, y = py })
                    elseif DEBUG and not ringPropsLogged then
                        ringPropsLogged = true
                        log("skipping old ring: transparency", tr, "color", cr, cg)
                    end
                end
            end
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
    local fireGap = endGap + FIRE_EXTRA_RATIO * (endGap / END_RATIO) -- ~3px before the end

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
            if dx > -3 and dy > -3 and math.abs(dx - dy) < 6 then
                local g = math.max(dx, dy)
                if not bestG or g < bestG then bestK, bestG = k, g end
            end
        end
        if bestK and bestG >= endGap - 2 and bestG <= fireGap then
            spots[bestK].zone = spots[bestK].zone + 1
        end
    end

    local t = clock()
    for k, s in pairs(spots) do
        local st = pressedInZone[k]
        if not st then
            st = { pressed = 0, lowSince = nil, seen = t }
            pressedInZone[k] = st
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
            log(string.format("%.3f", t), "fire", s.text, "spot", k, "inZone", s.zone, "alreadyPressed", st.pressed)
            if vk then tap(vk) end
            st.pressed = st.pressed + 1
        end
    end

    -- spots gone for a while (no live circle): forget
    for k, st in pairs(pressedInZone) do
        if t - st.seen > 0.3 then pressedInZone[k] = nil end
    end
end

-------------------------------------------------------------------------------
-- On-screen indicator (optional; skipped if Drawing / Vector2 unavailable)
-------------------------------------------------------------------------------
local label
pcall(function()
    label = Drawing.new("Text")
    label.Size = 18
    label.Center = true
    label.Outline = true
    label.Visible = true
    label.Color = Color3.new(0.22, 0.77, 0.73)
end)

local function updateIndicator(active)
    if not label then return end
    pcall(function()
        local w = 1920
        local cam = workspace.CurrentCamera
        local vx = xy(get(cam, "ViewportSize"))
        if vx then w = vx end
        label.Position = Vector2.new(w / 2, 8)
        label.Text = string.format("Miku AutoCircle %s | %s | presses: %d | misses: %d", VERSION, active and "ACTIVE" or "running", hits, misses)
    end)
end

-------------------------------------------------------------------------------
-- Main loop
-------------------------------------------------------------------------------
log("started", VERSION, "run", RUN_ID, "Drawing:", label ~= nil, "keypress:", type(keypress), "keyrelease:", type(keyrelease),
    "tick:", type(tick), "writefile:", type(writefile), "player:", LocalPlayer and get(LocalPlayer, "Name"))
flushLog()

-- one-time dump of what KeysFrame looks like the first time an Img shows up
local dumped = false
local function dumpFrame(kf)
    for _, c in ipairs(children(kf)) do
        local sx, sy = xy(get(c, "AbsoluteSize"))
        local px, py = xy(get(c, "AbsolutePosition"))
        local lbl = child(c, "TextLabel")
        log("  child", get(c, "Name"), get(c, "ClassName"), "abs size", sx, sy, "abs pos", px, py,
            "label", lbl and get(lbl, "Text"))
    end
end

local lastSeen = false
local lastFlush = clock()
while stillCurrent() do
    if clock() - lastFlush > 1 then lastFlush = clock(); flushLog() end
    local kf = findKeysFrame()
    if kf and not dumped then
        for _, c in ipairs(children(kf)) do
            if get(c, "Name") == "Img" then
                dumped = true
                log("first Img seen, KeysFrame contents:")
                dumpFrame(kf)
                break
            end
        end
    end
    if (kf ~= nil) ~= lastSeen then
        lastSeen = kf ~= nil
        log("KeysFrame", lastSeen and "found" or "not found")
    end
    updateIndicator(kf ~= nil)

    if kf then
        local ok, err = pcall(step, kf)
        if not ok then print("[MikuAC] error:", err) end
        wait_()
    else
        tracked = {}
        pressedInZone = {}
        wait_(0.25)
    end
end

-- a newer copy took over: stop quietly (don't overwrite its log)
print("[MikuAC] " .. VERSION .. " stopped: newer copy started")
pcall(function() label:Remove() end)
