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
local tracked = {}   -- [ring] = { size, t, rate, still, done }

local function centerOf(gui)
    local px, py = xy(get(gui, "AbsolutePosition"))
    local sx, sy = xy(get(gui, "AbsoluteSize"))
    if not px or not sx then return nil end
    return px + sx / 2, py + sy / 2, sx
end

local function step(kf)
    local circles, rings = {}, {}

    for _, img in ipairs(children(kf)) do
        if get(img, "Name") == "Img" then
            local lbl = child(img, "TextLabel")
            local txt = lbl and get(lbl, "Text") or ""
            if type(txt) == "string" and txt ~= "" and txt ~= ":(" then
                local cx, cy = centerOf(img)
                if cx then table.insert(circles, { gui = img, x = cx, y = cy, text = txt }) end
            elseif txt ~= ":(" then
                table.insert(rings, img)
            end
        end
    end

    local t = clock()
    local alive = {}

    for _, ring in ipairs(rings) do
        alive[ring] = true
        local rx, ry, size = centerOf(ring)
        local info = tracked[ring]

        if rx and not (info and info.done) then
            if not info then
                info = { size = size, t = t, rate = nil, changed = t, done = false }
                tracked[ring] = info
                log("new ring size", size)
            else
                local ds = info.size - size
                if ds > 0.01 then
                    local dt = t - info.t
                    if dt > 0 then
                        local r = ds / dt
                        info.rate = info.rate and (info.rate * 0.5 + r * 0.5) or r
                    end
                    info.size, info.t, info.changed = size, t, t
                end
            end
            -- was shrinking, and hasn't changed for 50ms -> ring finished
            local stopped = info.rate ~= nil and (t - info.changed) >= 0.05

            -- nearest circle = the one this ring belongs to
            local best, bestD
            for _, c in ipairs(circles) do
                local d = (c.x - rx) ^ 2 + (c.y - ry) ^ 2
                if not bestD or d < bestD then best, bestD = c, d end
            end

            if best then
                local circleSize = select(3, centerOf(best.gui)) or size
                -- ring ends roughly at (or slightly above) circle size
                local remaining = size - circleSize
                local timeLeft = (info.rate and info.rate > 0) and (remaining / info.rate) or nil

                local fire = stopped
                    or (timeLeft and timeLeft <= LEAD_TIME)
                    or remaining <= 0

                if fire then
                    local vk = labelToVK(best.text)
                    log("fire", best.text, "ring", size, "circle", circleSize, "timeLeft", timeLeft)
                    if vk then
                        info.done = true
                        spawn_(tap, vk)
                    else
                        log("unknown key label:", best.text)
                        info.done = true
                    end
                end
            end
        end
    end

    for ring in pairs(tracked) do
        if not alive[ring] then tracked[ring] = nil end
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
