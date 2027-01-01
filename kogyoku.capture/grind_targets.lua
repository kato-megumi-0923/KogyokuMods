-- grind_targets.lua
-- 一键刷怪（grind）所需的奇波元素表、特殊奇波判定规则与基础距离函数（从 kogyoku.world 抽离）。

local M = {}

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
    {id = 9, key = "kibo_elem_9", label = "暗"},
}

-- EMonsterSpecialType: 0=Normal, 1=Color, 2=Flash, 3=FlashAndColor, 4=Colorful, 5=FlashAndColorful.
M.kibo_catch_specials = {[1] = true, [3] = true, [4] = true, [5] = true}
M.kibo_flash_special = 2
M.kibo_special_labels = {
    [1] = "异色",
    [2] = "闪光",
    [3] = "闪光+异色",
    [4] = "星彩",
    [5] = "闪光+星彩",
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

-- 解析一键刷怪「指定击杀系列」多选配置（新字段 kibo_series 支持 '+' / ',' 分隔，未迁移时回退旧 kibo_series_1..3）
function M.parse_series_ids(kibo_series, has_new_field, legacy_series)
    local pet_ids = nil
    local function add_from_str(s)
        if type(s) ~= "string" or s == "" or s == "none" then return end
        for id in s:gmatch("%d+") do
            pet_ids = pet_ids or {}
            pet_ids[tonumber(id)] = true
        end
    end
    if has_new_field then
        add_from_str(kibo_series)
    else
        add_from_str(kibo_series)
        if not pet_ids and type(legacy_series) == "table" then
            for _, s in ipairs(legacy_series) do
                add_from_str(s)
            end
        end
    end
    return pet_ids
end

-- 解析一键刷怪「按元素筛选」多选配置（新字段 kibo_elements 为逗号分隔 ID，未迁移时回退旧 kibo_elem_1..9）
function M.parse_elements_map(kibo_elements_raw, legacy_elems)
    local elements = {}
    local any_elem = false
    if type(kibo_elements_raw) == "string" and kibo_elements_raw:match("%d") then
        local picked = {}
        for id in kibo_elements_raw:gmatch("%d+") do
            picked[tonumber(id)] = true
        end
        for _, elem in ipairs(M.kibo_elements) do
            local on = picked[elem.id] == true
            elements[elem.id] = on
            if on then any_elem = true end
        end
        return elements, any_elem
    end
    for _, elem in ipairs(M.kibo_elements) do
        local on = true
        if type(legacy_elems) == "table" and legacy_elems[elem.id] ~= nil then
            on = legacy_elems[elem.id] == true
        end
        elements[elem.id] = on
        if on then any_elem = true end
    end
    return elements, any_elem
end

function M.distance(x, y, z, px, py, pz, radius)
    local dx, dy, dz = x - px, y - py, z - pz
    local sq = dx * dx + dy * dy + dz * dz
    if sq <= radius * radius then return math.floor(math.sqrt(sq) + 0.5), sq end
end

function M.gather_range()
    return 2
end

return M
