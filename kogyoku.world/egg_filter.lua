-- egg_filter.lua
-- 一键收蛋筛选规则：支持按星级（2★/3★/4★）、蛋种/属性、以及指定产蛋窝（11 个奇波产蛋窝）精准过滤。

local M = {}

-- 野外蛋 spawnerId 静态分类表（来源：CN/tables/pet_egg.json + world_reborn_action.json + apc/kibo_eggs.json）
-- rarity: 2=2★蓝蛋, 3=3★紫蛋, 4=4★金蛋
-- type_key:
--   general          = 综合未知蛋（恩赞/丰壤）
--   elem_1..elem_9   = 九大元素蛋（1火 2风 3地 4木 5冰 6水 7雷 8光 9暗）
--   gold_zhuohua     = 灼华之蛋 / 光滑的灼华之蛋
--   gold_chiyan      = 炽炎之蛋 / 光滑的炽炎之蛋
--   gold_baolan      = 宝蓝之蛋 / 光滑的宝蓝之蛋
--   gold_rongxue     = 绒雪之蛋 / 光滑的绒雪之蛋
--   gold_fengyi      = 风翼之蛋 / 光滑的风翼之蛋
--   gold_leiguang    = 雷光之蛋 / 光滑的雷光之蛋
--   fixed_huohuaque  = 火花雀蛋（固定点位）
--   fixed_roufengying= 柔风鹰蛋（固定点位）
--   fixed_other      = 其他奇波专属蛋（551100~551136 等）
local SPAWNER_INFO = {
    -- 新芽山谷动态蛋池（map 100）
    [550001] = {rarity = 2, type_key = "general"},
    [550002] = {rarity = 3, type_key = "general"},
    [550003] = {rarity = 3, type_key = "elem_1"}, -- 火
    [550004] = {rarity = 3, type_key = "elem_6"}, -- 水
    [550005] = {rarity = 3, type_key = "elem_5"}, -- 冰
    [550006] = {rarity = 3, type_key = "elem_2"}, -- 风
    [550007] = {rarity = 3, type_key = "elem_4"}, -- 木
    [550008] = {rarity = 3, type_key = "elem_3"}, -- 地
    [550009] = {rarity = 3, type_key = "elem_7"}, -- 雷
    [550010] = {rarity = 3, type_key = "elem_8"}, -- 光
    [550011] = {rarity = 3, type_key = "elem_9"}, -- 暗
    [550012] = {rarity = 4, type_key = "gold_zhuohua"},
    [550013] = {rarity = 4, type_key = "gold_chiyan"},
    [550014] = {rarity = 4, type_key = "gold_baolan"},
    [550015] = {rarity = 4, type_key = "gold_rongxue"},
    [550016] = {rarity = 4, type_key = "gold_fengyi"},
    [550017] = {rarity = 4, type_key = "gold_leiguang"},

    -- 弗利斯城邦动态蛋池（map 101）
    [550018] = {rarity = 2, type_key = "general"},
    [550019] = {rarity = 3, type_key = "general"},
    [550020] = {rarity = 3, type_key = "elem_1"}, -- 火
    [550021] = {rarity = 3, type_key = "elem_6"}, -- 水
    [550022] = {rarity = 3, type_key = "elem_5"}, -- 冰
    [550023] = {rarity = 3, type_key = "elem_2"}, -- 风
    [550024] = {rarity = 3, type_key = "elem_4"}, -- 木
    [550025] = {rarity = 3, type_key = "elem_3"}, -- 地
    [550026] = {rarity = 3, type_key = "elem_7"}, -- 雷
    [550027] = {rarity = 3, type_key = "elem_8"}, -- 光
    [550028] = {rarity = 3, type_key = "elem_9"}, -- 暗
    [550029] = {rarity = 4, type_key = "gold_zhuohua"},
    [550030] = {rarity = 4, type_key = "gold_chiyan"},
    [550031] = {rarity = 4, type_key = "gold_baolan"},
    [550032] = {rarity = 4, type_key = "gold_rongxue"},
    [550033] = {rarity = 4, type_key = "gold_fengyi"},
    [550034] = {rarity = 4, type_key = "gold_leiguang"},

    -- 固定点位专属蛋
    [552012] = {rarity = 2, type_key = "fixed_huohuaque"},
    [552013] = {rarity = 3, type_key = "fixed_roufengying"},
}

-- 551100~551136：奇波专属蛋（含产蛋窝产出的专属蛋）
local KIBO_SPAWNER_RARITY = {
    [551100] = 2, [551101] = 2, [551102] = 2, [551103] = 2, [551105] = 2,
    [551106] = 2, [551109] = 2, [551111] = 2, [551113] = 2, [551114] = 2,
    [551118] = 2, [551119] = 2, [551120] = 2, [551121] = 2, [551128] = 2,
    [551133] = 2, [551134] = 2, [551135] = 2, [551136] = 2,
    [551104] = 3, [551107] = 3, [551108] = 3, [551110] = 3, [551112] = 3,
    [551115] = 3, [551116] = 3, [551117] = 3, [551122] = 3, [551123] = 3,
    [551124] = 3, [551127] = 3, [551129] = 3, [551130] = 3, [551131] = 3,
    [551132] = 3,
}
for sp, rarity in pairs(KIBO_SPAWNER_RARITY) do
    SPAWNER_INFO[sp] = {
        rarity = rarity,
        type_key = (sp == 551106 and "fixed_huohuaque")
            or (sp == 551112 and "fixed_roufengying")
            or "fixed_other",
    }
end
for sp = 552001, 552010 do
    SPAWNER_INFO[sp] = {rarity = 2, type_key = "general"}
end

-- exploration_points.lua 中固定奇波蛋的 worldMapId -> spawnerId 映射（未进入 AOI 时也能直接判定）
local FIXED_EGG_SPAWNER = {
    -- map 100
    [2100014] = 550001,
    [2100020] = 552012,
    [2100026] = 552012,
    [2100030] = 550001,
    [2100035] = 552012,
    -- map 101
    [300031]  = 552013,
    [300036]  = 550001,
    [1301243] = 552013,
    [1301247] = 550001,
    [1301248] = 552013,
}

-- 全部 11 个奇波产蛋窝（按 event_id 索引）
M.NEST_INFO = {
    [100002] = {nest_id = 4800006, map_id = 100, rarity = 2, name = "苗鸡"},
    [100012] = {nest_id = 4800007, map_id = 100, rarity = 2, name = "火花雀"},
    [100013] = {nest_id = 4800008, map_id = 100, rarity = 3, name = "小浮蝶"},
    [100014] = {nest_id = 4800009, map_id = 100, rarity = 2, name = "目绒兔"},
    [100017] = {nest_id = 4800012, map_id = 100, rarity = 3, name = "岩甲蜥"},
    [100020] = {nest_id = 4800015, map_id = 100, rarity = 3, name = "柔风鹰"},
    [100021] = {nest_id = 4800016, map_id = 100, rarity = 2, name = "菇噜噜"},
    [100024] = {nest_id = 4800018, map_id = 100, rarity = 3, name = "铁球蜥"},
    [100026] = {nest_id = 4800020, map_id = 100, rarity = 2, name = "嘟噜"},
    [100027] = {nest_id = 4800021, map_id = 100, rarity = 2, name = "加多利"},
    [101001] = {nest_id = 4800024, map_id = 101, rarity = 3, name = "布鲁达"},
}

local function parse_csv_set(raw, as_number)
    if type(raw) ~= "string" then return nil, 0 end
    local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" or trimmed:lower() == "none" then
        return nil, 0
    end
    local set, count = {}, 0
    for token in trimmed:gmatch("[^,%s;|]+") do
        local key = as_number and tonumber(token) or token
        if key ~= nil and not set[key] then
            set[key] = true
            count = count + 1
        end
    end
    if count == 0 then return nil, 0 end
    return set, count
end

function M.spawner_info(spawner_id)
    if type(spawner_id) ~= "number" then return nil end
    return SPAWNER_INFO[spawner_id]
end

function M.fixed_spawner_id(world_map_id)
    if type(world_map_id) ~= "number" then return nil end
    return FIXED_EGG_SPAWNER[world_map_id]
end

function M.from_settings(ctx)
    local nests_enabled = ctx.setting("collect_egg_nests", true) == true
    local raw_rarities = ctx.setting("egg_rarities", "2,3,4")
    local rarities, rarity_count = parse_csv_set(raw_rarities, true)
    local raw_types = ctx.setting("egg_types", "")
    local types, type_count = parse_csv_set(raw_types, false)
    local raw_nests = ctx.setting("egg_nest_targets", "")
    local nest_events, nest_count = parse_csv_set(raw_nests, true)

    return {
        wild_enabled = rarity_count > 0,
        rarities = rarities,         -- nil 表示不收野外散蛋（当 wild_enabled == false）
        rarity_count = rarity_count,
        types = types,               -- nil 表示全部蛋种不限
        type_count = type_count,
        nests_enabled = nests_enabled,
        nest_events = nest_events,   -- nil 表示全部产蛋窝不限
        nest_count = nest_count,
    }
end

local function nest_event_allowed(filter, event_id)
    if not filter.nests_enabled then return false end
    if not filter.nest_events then return true end
    return event_id ~= nil and filter.nest_events[event_id] == true
end

function M.matches_nest(filter, target)
    if not filter then return true end
    if not target or target.kind ~= "egg_nest" then return false end
    return nest_event_allowed(filter, target.event_id)
end

function M.matches_egg(filter, target, id)
    if not filter then return true end
    if not target or target.kind ~= "egg" then return false end

    -- 归属于某个产蛋窝的蛋（已孵出但未拾取）：开启产蛋窝时跟随产蛋窝筛选，避免触发指定窝却被野外星级过滤掉
    local nest_event = target.nest_event_id or target.event_id
    if nest_event and M.NEST_INFO[nest_event] then
        if filter.nests_enabled then
            return nest_event_allowed(filter, nest_event)
        end
        -- 关闭产蛋窝时，如果野外蛋已禁用则不捡；否则按野外蛋规则继续判断
    end

    if not filter.wild_enabled then return false end

    local sp = target.spawner_id or M.fixed_spawner_id(id)
    local info = sp and SPAWNER_INFO[sp] or nil
    if not info then
        -- 未知新增 spawnerId 时：仅在未做星级/蛋种收窄时放行，避免漏收新版本蛋
        return filter.rarity_count >= 3 and filter.types == nil
    end

    if filter.rarities and not filter.rarities[info.rarity] then
        return false
    end
    if filter.types and not filter.types[info.type_key] then
        return false
    end
    return true
end

function M.matches(filter, target, id)
    if not filter or not target then return true end
    if target.kind == "egg_nest" then
        return M.matches_nest(filter, target)
    elseif target.kind == "egg" then
        return M.matches_egg(filter, target, id)
    end
    return true
end

function M.from_marker_settings(ctx)
    local raw_rarities = ctx.setting("marker_egg_rarities", "3,4")
    local rarities, rarity_count = parse_csv_set(raw_rarities, true)
    local raw_types = ctx.setting("marker_egg_types", "")
    local types, type_count = parse_csv_set(raw_types, false)

    local rparts = {}
    for _, r in ipairs({2, 3, 4}) do
        if rarities and rarities[r] then rparts[#rparts + 1] = tostring(r) end
    end
    local tparts = {}
    if types then
        for k in pairs(types) do tparts[#tparts + 1] = k end
        table.sort(tparts)
    end
    return {
        enabled = rarity_count > 0,
        rarities = rarities,
        rarity_count = rarity_count,
        types = types,
        type_count = type_count,
        sig = table.concat(rparts, ",") .. "|" .. table.concat(tparts, ","),
    }
end

local function nest_egg_type_key(event_id)
    if event_id == 100012 then return "fixed_huohuaque" end
    if event_id == 100020 then return "fixed_roufengying" end
    return "fixed_other"
end

function M.matches_marker_egg(filter, target, id)
    if not filter then return true end
    if not target or target.kind ~= "egg" then return true end
    if not filter.enabled then return false end

    local sp = target.spawner_id or M.fixed_spawner_id(id)
    local info = sp and SPAWNER_INFO[sp] or nil
    local rarity, type_key
    if info then
        rarity, type_key = info.rarity, info.type_key
    else
        local nest_event = target.nest_event_id or target.event_id
        local ninfo = nest_event and M.NEST_INFO[nest_event] or nil
        if ninfo then
            rarity = ninfo.rarity
            type_key = nest_egg_type_key(nest_event)
        end
    end

    if not rarity then
        -- 未知新增 spawnerId 时：仅在全选星级且不限蛋种时放行，避免收窄星级后误标垃圾蛋
        return filter.rarity_count >= 3 and filter.types == nil
    end
    if filter.rarities and not filter.rarities[rarity] then
        return false
    end
    if filter.types and not filter.types[type_key] then
        return false
    end
    return true
end

function M.describe(filter)
    if not filter then return "奇波蛋" end
    local parts = {}
    if filter.wild_enabled then
        local stars = {}
        for _, r in ipairs({2, 3, 4}) do
            if filter.rarities and filter.rarities[r] then
                stars[#stars + 1] = tostring(r + 1) .. "★"
            end
        end
        local wild_label = (#stars == 3) and "奇波蛋" or (table.concat(stars, "/") .. "奇波蛋")
        if filter.type_count and filter.type_count > 0 then
            wild_label = wild_label .. ("(限%d类)"):format(filter.type_count)
        end
        parts[#parts + 1] = wild_label
    end
    if filter.nests_enabled then
        if filter.nest_count and filter.nest_count > 0 then
            parts[#parts + 1] = ("指定产蛋窝(%d个)"):format(filter.nest_count)
        else
            parts[#parts + 1] = "产蛋点"
        end
    end
    if #parts == 0 then
        return "奇波蛋（未选择目标）"
    end
    return table.concat(parts, "与")
end

return M
