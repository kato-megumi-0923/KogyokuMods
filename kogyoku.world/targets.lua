local M = {default_range = 5000, default_nearby_range = 350}

M.exploration_kinds = {"puzzle", "challenge", "wumi", "photo", "repair", "egg_nest", "portal"}
M.exploration_labels = {puzzle = "奇波解谜", challenge = "探索挑战", wumi = "乌咪", photo = "拍照点",
                        repair = "待修复建筑", egg_nest = "待产蛋点", portal = "鸣雷之门"}

-- ElementTypeTpl / EDamageElementalType IDs for wild Kibos.
M.kibo_elements = {
    {id = 1, key = "kibo_elem_1", label = "火"},
    {id = 2, key = "kibo_elem_2", label = "风"},
    {id = 3, key = "kibo_elem_3", label = "地"},
    {id = 4, key = "kibo_elem_4", label = "木"},
    {id = 5, key = "kibo_elem_5", label = "冰"},
    {id = 6, key = "kibo_elem_6", label = "水"},
    {id = 7, key = "kibo_elem_7", label = "雷"},
    {id = 8, key = "kibo_elem_8", label = "光"},
    {id = 9, key = "kibo_elem_9", label = "暗"}
}

-- EMonsterSpecialType: 0=Normal, 1=Color, 2=Flash, 3=FlashAndColor, 4=Colorful, 5=FlashAndColorful.
M.kibo_catch_specials = {[1] = true, [3] = true, [4] = true, [5] = true}
M.kibo_flash_special = 2
M.kibo_special_labels = {
    [1] = "异色",
    [2] = "闪光",
    [3] = "闪光+异色",
    [4] = "星彩",
    [5] = "闪光+星彩"
}

function M.kibo_special_label(special_type)
    return M.kibo_special_labels[special_type] or "特殊"
end

function M.kibo_special_action(special_type, keep_flash)
    if M.kibo_catch_specials[special_type] then return "catch" end
    if special_type == M.kibo_flash_special then return keep_flash == false and "catch" or "keep" end
    return "kill"
end

function M.kibo_element_match(enemy_elements, enabled_elements)
    if not enemy_elements or not enabled_elements then return false end
    for i = 1, #enemy_elements do
        if enabled_elements[enemy_elements[i]] then return true end
    end
    return false
end

function M.counts()
    return {chest = 0, mimic = 0, egg = 0, star = 0, special_kibo = 0,
            puzzle = 0, challenge = 0, wumi = 0, photo = 0, repair = 0, egg_nest = 0, portal = 0}
end

function M.enabled_mask(enabled)
    local mask = (enabled.chest and 1 or 0) + (enabled.egg and 2 or 0) + (enabled.star and 4 or 0)
    for i, kind in ipairs(M.exploration_kinds) do
        if enabled[kind] then mask = mask | (4 << i) end
    end
    if enabled.special_kibo then mask = mask | (4 << (#M.exploration_kinds + 1)) end
    if enabled.mimic then mask = mask | (4 << (#M.exploration_kinds + 2)) end
    return mask
end

-- CN world_spawner chest opening configuration (208). The random silver
-- chests use their own color so they can be picked out from fixed silver chests.
local chests = {
    [50000] = "wooden", [50001] = "wooden", [50002] = "wooden", [50003] = "wooden", [50004] = "wooden",
    [49997] = "iron", [49998] = "iron", [49999] = "iron",
    [50010] = "iron", [50011] = "iron", [50012] = "iron", [50013] = "iron", [50014] = "iron",
    [50020] = "silver", [50021] = "silver", [50023] = "silver", [50024] = "silver",
    [50100] = "silver", [50101] = "silver", [50102] = "silver",
    [50060] = "purple", [50061] = "purple", [50062] = "purple",
    [50030] = "gold", [50031] = "gold", [50032] = "gold", [50033] = "gold", [50034] = "gold", [50103] = "gold",
    [50040] = "holy", [50041] = "holy",
    [50050] = "dark", [50051] = "dark"
}

-- Exact contiguous runs of world_spawner records of type 60 with the egg
-- pickup interaction (30). Other records with nearby IDs include quest props.
local egg_ids = {{550001, 550034}, {551100, 551124}, {551126, 551136},
                 {552001, 552010}, {552012, 552013}}

-- CN world_spawner renewable resources (objectType 12). Fruit trees and sap stones
-- that require woodcutting follow the tree toggle; dense shrubs have their own toggle.
local gathering = {}
for _, group in ipairs({
    {"gather_items", 63, {11010, 11080, 11120, 11340, 11370, 11380, 11390, 11400,
                          11410, 11420, 11430, 11440, 11450, 11470, 11480, 11510, {11530, 11533}, {11540, 11542},
                          {11550, 11552}, {11560, 11562}, {11580, 11582}, 11596, 11602, 11607, {40401, 40402}}},
    {"gather_items", 84, {{11543, 11545}}},
    {"gather_items", 85, {{11546, 11548}}},
    {"gather_shrubs", 63, {{11190, 11193}, {11200, 11203}, {11210, 11211}, {11220, 11223},
                           {11230, 11233}, 11240, {11250, 11251}, 11261}},
    {"gather_attack", 8002, {11040, 11050, {11064, 11065}, 11070, 11130, 11140, 11150, 11160, 11170}},
    {"gather_trees", 63, {11605}},
    {"gather_trees", 67, {{11000, 11004}, 11020, 11030, {11090, 11091}, 11100, 11110,
                          11460, {11594, 11595}, 40273, 40397}},
    {"gather_mining", 63, {11606}},
    {"gather_mining", 67, {{10560, 10568}, {10570, 10573}, {10650, 10672},
                           {11270, 11271}, {11500, 11501}, {11520, 11522}, {11586, 11591}, 11593, 11598, 11600,
                           {11603, 11604}, 40403, 40405}},
    {"gather_mining", 320, {{10640, 10641}, 11592}}
}) do
    local category, interaction, spawners = table.unpack(group)
    local resource = {category = category, interact_id = interaction}
    for _, spawner in ipairs(spawners) do
        if type(spawner) == "number" then
            gathering[spawner] = resource
        else
            for id = spawner[1], spawner[2] do gathering[id] = resource end
        end
    end
end

-- EDamageElementalType fallback for 8002 elemental breakables (matches advElemental).
local gather_elements = {
    [11040] = 4, -- Wood
    [11050] = 2, -- Wind
    [11064] = 8, [11065] = 8, -- Lumiere
    [11070] = 3, -- Earth
    [11130] = 6, -- Aqua
    [11140] = 9, [11141] = 9, -- Dark
    [11150] = 7, [11151] = 7, -- Thunder
    [11160] = 5, -- Ice
    [11170] = 1  -- Fire
}

-- Configured interaction ranges from TDWorldInteractTable (8002 uses a safe 12 m
-- direct-damage range so the character stays outside elemental AoE hazards).
local gather_ranges = {[63] = 3, [67] = 2, [84] = 2, [85] = 1.5, [320] = 4, [8002] = 12}

function M.gather_resource(spawner_id)
    return gathering[spawner_id]
end

function M.gather_spawners()
    return gathering
end

function M.gather_element(spawner_id)
    return gather_elements[spawner_id] or 0
end

function M.gather_range(interact_id, category, scale)
    local base = gather_ranges[interact_id] or 2
    if interact_id == 63 or interact_id == 84 or interact_id == 85 then
        if type(scale) == "number" and scale > 0 then
            return math.max(0.4, math.min(base * scale, 4.5))
        end
        if category == "gather_shrubs" and interact_id == 63 then return 1.45 end
    end
    return base
end

function M.kind(id)
    if id == 8001700 then return "star" end
    -- Reborn actions use 50022 for the box and a separate ID for the enemy it releases.
    if id == 50022 then return "mimic", "mimic" end
    local chest_type = chests[id]
    if chest_type then return "chest", chest_type end
    if id < 550001 or id > 552013 then return nil end
    for _, span in ipairs(egg_ids) do
        if id >= span[1] and id <= span[2] then return "egg" end
    end
end

function M.range(value, fallback)
    value = tonumber(value)
    if not value or value ~= value or value < 1 or value > 50000 then return fallback or M.default_range end
    return math.floor(value)
end

function M.distance(x, y, z, px, py, pz, radius)
    local dx, dy, dz = x - px, y - py, z - pz
    local sq = dx * dx + dy * dy + dz * dz
    if sq <= radius * radius then return math.floor(math.sqrt(sq) + 0.5), sq end
end

function M.visible_distance(g, target, enabled, px, py, pz, radius)
    if enabled[target.kind] and (not target.unit or not g.invoke(target.unit, "IsDispose", {})) then
        if target.kind == "special_kibo" then radius = math.huge end
        return M.distance(target.x, target.y, target.z, px, py, pz, radius)
    end
end

-- MainCityGuidePoint limits HUD positions to an ellipse 65% of the viewport size.
function M.place(x, y, depth, width, height)
    local cx, cy = width / 2, height / 2
    local dx, dy = x - cx, y - cy
    if depth <= 0 then dx, dy = -dx, -dy end
    -- The perspective projection can be non-finite exactly at the camera plane.
    dx = dx == dx and math.max(-1e30, math.min(1e30, dx)) or 0
    dy = dy == dy and math.max(-1e30, math.min(1e30, dy)) or 0
    local rx, ry = math.max(1, cx * 0.65), math.max(1, cy * 0.65)
    local radial = (dx / rx) ^ 2 + (dy / ry) ^ 2
    if depth > 0 and radial <= 1 then return cx + dx, cy + dy end
    if radial == 0 then return cx, cy - ry, -math.pi / 2 end
    local edge = 1 / math.sqrt(radial)
    return cx + dx * edge, cy + dy * edge, math.atan(dy, dx)
end

return M
