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

local LEAD_TIME = 0.03  -- press this long before the ring finishes (game allows 0.06)
local HOLD_TIME = 0.03  -- how long the key is held down
local DEBUG     = true  -- print what the script sees to the console

-------------------------------------------------------------------------------
-- Safe helpers (anything Matcha doesn't support just returns nil)
-------------------------------------------------------------------------------
-- Log goes to the console AND to <matcha workspace>/miku_ac_log.txt
local LOG_FILE = "miku_ac_log.txt"
local logLines = {}
local logDirty = false

local function log(...)
    if not DEBUG then return end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    local line = table.concat(parts, " ")
    print("[MikuAC] " .. line)
    if #logLines < 400 then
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
local tracked = {}   -- [key] = { gap, t, rate, changed, done }

local function step(kf)
    local circles, rings = {}, {}

    for _, img in ipairs(children(kf)) do
        if get(img, "Name") == "Img" then
            local lbl = child(img, "TextLabel")
            local txt = lbl and get(lbl, "Text")
            local px, py = xy(get(img, "AbsolutePosition"))
            if px then
                if lbl then
                    -- circle (has a TextLabel); skip finished ones ("" or ":(")
                    if type(txt) == "string" and txt ~= "" and txt ~= ":(" then
                        table.insert(circles, { x = px, y = py, text = txt })
                    end
                else
                    table.insert(rings, { x = px, y = py })
                end
            end
        end
    end

    local t = clock()
    local alive = {}

    for _, c in ipairs(circles) do
        local key = string.format("%d|%d|%s", math.floor(c.x + 0.5), math.floor(c.y + 0.5), c.text)
        alive[key] = true

        -- this circle's ring: up-left of the circle, nearest one
        local gap
        for _, r in ipairs(rings) do
            local dx, dy = c.x - r.x, c.y - r.y
            if dx > -3 and dy > -3 and math.abs(dx - dy) < 15 then
                local g = math.max(dx, dy)
                if not gap or g < gap then gap = g end
            end
        end

        local info = tracked[key]
        if not info then
            info = { gap = gap, t = t, rate = nil, changed = t, done = false }
            tracked[key] = info
            log("new circle", c.text, "at", key, "gap", gap)
        end

        if gap and not info.done then
            if info.gap and info.gap - gap > 0.05 then
                local dt = t - info.t
                if dt > 0 then
                    local r = (info.gap - gap) / dt
                    info.rate = info.rate and (info.rate * 0.5 + r * 0.5) or r
                end
                info.t, info.changed = t, t
            end
            info.gap = gap

            local timeLeft = (info.rate and info.rate > 0) and (gap / info.rate) or nil
            local stopped = info.rate ~= nil and (t - info.changed) >= 0.05

            if gap <= 1 or stopped or (timeLeft and timeLeft <= LEAD_TIME) then
                info.done = true
                local vk = labelToVK(c.text)
                log("fire", c.text, "gap", gap, "rate", info.rate, "timeLeft", timeLeft, "stopped", stopped)
                if vk then
                    tap(vk) -- direct call: task.spawn didn't run in Matcha
                else
                    log("unknown key label:", c.text)
                end
            end
        end
    end

    for key in pairs(tracked) do
        if not alive[key] then tracked[key] = nil end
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
        label.Text = string.format("Miku AutoCircle | %s | hits: %d", active and "ACTIVE" or "running", hits)
    end)
end

-------------------------------------------------------------------------------
-- Main loop
-------------------------------------------------------------------------------
log("started", "Drawing:", label ~= nil, "keypress:", type(keypress), "keyrelease:", type(keyrelease),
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
while true do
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
        wait_(0.25)
    end
end
