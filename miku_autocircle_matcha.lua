--[[
  Hatsune Miku auto-circle (Matcha, external / no hooks)

  How the game's minigame works (PlayerGui.HUD.KeysFrame.MikuOsu1):
    * Server invokes MikuCheck(approachTime, window, label, key, key2, pos)
    * Two "Img" ImageLabels are cloned into KeysFrame at the same Position:
        - Circle copy: has a TextLabel child showing the key to press
        - Ring copy:   tweens LINEARLY down to Size 0.32 over approachTime
    * A press counts as a hit if it lands no earlier than 0.06s before the
      ring reaches 0.32, and before the window closes.

  This script reads those Imgs every frame, measures how fast each ring
  shrinks, and taps the circle's key when the ring is ~0.02s from 0.32.
]]

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------
local TARGET_SCALE = 0.32  -- ring end size, from the game's tween
local LEAD_TIME    = 0.02  -- press this many seconds before ring hits target (game allows 0.06)
local HOLD_TIME    = 0.03  -- key down duration
local ENABLED      = true

-------------------------------------------------------------------------------
-- Key label -> Windows virtual-key code (Matcha keypress uses VK codes)
-------------------------------------------------------------------------------
local VK_SPECIAL = {
    SPACE = 0x20, SHIFT = 0x10, CTRL = 0x11, TAB = 0x09,
    UP = 0x26, DOWN = 0x28, LEFT = 0x25, RIGHT = 0x27,
    ["↑"] = 0x26, ["↓"] = 0x28, ["←"] = 0x25, ["→"] = 0x27,
}

local function labelToVK(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("%s+", ""):upper()
    if text == "" or text == ":(" then return nil end
    if VK_SPECIAL[text] then return VK_SPECIAL[text] end
    if #text == 1 then
        local b = string.byte(text)
        if (b >= 65 and b <= 90) or (b >= 48 and b <= 57) then
            return b -- A-Z / 0-9 VK codes equal their ASCII codes
        end
    end
    return nil
end

local function tap(vk)
    keypress(vk)
    task.wait(HOLD_TIME)
    keyrelease(vk)
end

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

local function now()
    return os.clock()
end

local function scaleX(gui)
    local ok, v = pcall(function() return gui.Size.X.Scale end)
    if ok and type(v) == "number" then return v end
    return nil
end

local function posKey(gui)
    local ok, p = pcall(function() return gui.Position end)
    if not ok or not p then return nil end
    return string.format("%.3f|%.3f", p.X.Scale, p.Y.Scale)
end

local function findKeysFrame()
    local pg = LocalPlayer:FindFirstChild("PlayerGui")
    local hud = pg and pg:FindFirstChild("HUD")
    return hud and hud:FindFirstChild("KeysFrame")
end

-------------------------------------------------------------------------------
-- Ring tracking: we sample each ring's size over time to get its shrink rate
-------------------------------------------------------------------------------
local tracked = {}   -- [ringInstance] = { lastScale, lastTime, rate, done }

local function step(keysFrame)
    local circles = {}   -- posKey -> circle Img
    local rings = {}

    for _, img in ipairs(keysFrame:GetChildren()) do
        if img.Name == "Img" then
            -- Only the circle gets its TextLabel filled with the key, so a
            -- non-empty label = circle; anything else is a ring
            local lbl = img:FindFirstChild("TextLabel")
            local txt = lbl and lbl.Text or ""
            if txt ~= "" and txt ~= ":(" then
                local k = posKey(img)
                if k then circles[k] = img end
            else
                table.insert(rings, img)
            end
        end
    end

    local t = now()
    local alive = {}

    for _, ring in ipairs(rings) do
        alive[ring] = true
        local s = scaleX(ring)
        local info = tracked[ring]

        if s and not (info and info.done) then
            if not info then
                info = { lastScale = s, lastTime = t, rate = nil, done = false }
                tracked[ring] = info
            else
                local dt = t - info.lastTime
                local ds = info.lastScale - s
                if dt > 0 and ds > 0 then
                    local r = ds / dt
                    info.rate = info.rate and (info.rate * 0.6 + r * 0.4) or r
                end
                info.lastScale, info.lastTime = s, t
            end

            -- Ring position tweens onto the circle, so match by the circle's spot
            local circle = circles[posKey(ring) or ""]
            if not circle then
                -- fallback: nearest circle by position
                local best, bestD
                for _, c in pairs(circles) do
                    local ok, d = pcall(function()
                        local a, b = ring.Position, c.Position
                        return math.abs(a.X.Scale - b.X.Scale) + math.abs(a.Y.Scale - b.Y.Scale)
                    end)
                    if ok and (not bestD or d < bestD) then best, bestD = c, d end
                end
                circle = best
            end

            if circle then
                local remaining = s - TARGET_SCALE
                local timeLeft = (info.rate and info.rate > 0) and (remaining / info.rate) or nil

                if remaining <= 0.002 or (timeLeft and timeLeft <= LEAD_TIME) then
                    local vk = labelToVK(circle.TextLabel.Text)
                    if vk then
                        info.done = true
                        task.spawn(tap, vk)
                    end
                end
            end
        end
    end

    -- drop rings that were destroyed
    for ring in pairs(tracked) do
        if not alive[ring] then tracked[ring] = nil end
    end
end

-------------------------------------------------------------------------------
-- On-screen indicator (Drawing API, top-center of the screen)
-------------------------------------------------------------------------------
local indicator = {}

local function viewportWidth()
    local ok, w = pcall(function() return workspace.CurrentCamera.ViewportSize.X end)
    return (ok and type(w) == "number" and w > 0) and w or 1920
end

local function newDrawing(kind, props)
    local ok, obj = pcall(Drawing.new, kind)
    if not ok or not obj then return nil end
    for k, v in pairs(props) do pcall(function() obj[k] = v end) end
    return obj
end

local BOX_W, BOX_H = 230, 24

indicator.bg = newDrawing("Square", {
    Filled = true, Color = Color3.fromRGB(20, 20, 28), Transparency = 0.8,
    Size = Vector2.new(BOX_W, BOX_H), Visible = true,
})
indicator.bar = newDrawing("Square", {
    Filled = true, Color = Color3.fromRGB(57, 197, 187), Transparency = 1,
    Size = Vector2.new(BOX_W, 2), Visible = true,
})
indicator.text = newDrawing("Text", {
    Text = "", Size = 16, Center = true, Outline = true,
    Color = Color3.fromRGB(255, 255, 255), Visible = true,
})

local hits = 0
local function updateIndicator(active)
    local x = viewportWidth() / 2 - BOX_W / 2
    local y = 6
    if indicator.bg then indicator.bg.Position = Vector2.new(x, y) end
    if indicator.bar then indicator.bar.Position = Vector2.new(x, y + BOX_H - 2) end
    if indicator.text then
        indicator.text.Position = Vector2.new(x + BOX_W / 2, y + 4)
        indicator.text.Text = ("Miku AutoCircle  |  %s  |  hits: %d"):format(active and "ACTIVE" or "running", hits)
        indicator.text.Color = active and Color3.fromRGB(57, 197, 187) or Color3.fromRGB(255, 255, 255)
    end
end

-- count presses for the indicator
local rawTap = tap
tap = function(vk)
    hits = hits + 1
    rawTap(vk)
end

-------------------------------------------------------------------------------
-- Main loop
-------------------------------------------------------------------------------
print("[Miku AutoCircle] running")

while ENABLED do
    local kf = findKeysFrame()
    updateIndicator(kf ~= nil)
    if kf then
        local ok, err = pcall(step, kf)
        if not ok then warn("[Miku AutoCircle] " .. tostring(err)) end
        task.wait() -- every frame while the frame exists
    else
        table.clear(tracked)
        task.wait(0.25)
    end
end

for _, d in pairs(indicator) do pcall(function() d:Remove() end) end
