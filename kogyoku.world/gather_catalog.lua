-- gather_catalog.lua
-- 从游戏原生本地化表（TDWorldCollectingTable / TDWorldSpawnerTable）提取全部可采物资名称，
-- 并按当前地图剩余点位写出 catalog.json，供小玉工具箱 checklist 精准多选与 auto_collect 过滤使用。

local targets = require("targets")
local M = {}

local none = {}
local int_arg = {"System.Int32"}
local obj_type_arg = {"Lens.Gameplay.Modules.Azur.EWorldObjectType"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}
local resource_type = 12

local MAP_NAMES = {
    [100] = "新芽山谷",
    [101] = "弗利斯城邦",
    [200] = "夏露露村",
}

local CAT_ORDER = {
    {id = "gather_items",  name = "花草与果蔬"},
    {id = "gather_trees",  name = "砍树与果树"},
    {id = "gather_mining", name = "矿石与石材"},
    {id = "gather_attack", name = "元素采集物"},
    {id = "gather_shrubs", name = "野外灌木"},
}

-- 跨大类同名物资的唯一归属优先级：
-- 1. 元素采集物（余烬菇 / 震雷果 的徒手变体 40401/40402 归入元素采集物，避免与花草重复）
-- 2. 花草与果蔬（纤维 同时存在于花草与砍树，统一归入花草与果蔬；勾选后底层仍会同时采全部纤维点位）
local OWNER_PRIORITY = {
    "gather_attack",
    "gather_items",
    "gather_trees",
    "gather_mining",
    "gather_shrubs",
}

-- 家园可种植作物置顶梯度（兼容国服简中 / 台服繁中）：
-- 1 = 农作物（普通xxx 11 种，排最顶上）
-- 2 = 云棉（紧接在月麻前面）
-- 3 = 月麻
-- 4 = 其余野外花草
local function plantable_rank(name)
    if type(name) ~= "string" or name == "" then return 4 end
    if name:sub(1, 6) == "普通" then return 1 end -- UTF-8「普通」占 6 字节
    if name == "云棉" or name == "雲棉" then return 2 end
    if name == "月麻" then return 3 end
    return 4
end

local global_names_loaded = false
local spawner_to_name = {} -- [spawner_id] = localized_name
local name_owner_cat = {}  -- [localized_name] = primary category id（保证跨大类无重复条目）
local cat_all_names = {
    gather_items = {},
    gather_trees = {},
    gather_mining = {},
    gather_attack = {},
    gather_shrubs = {},
}

local function json_escape(s)
    s = tostring(s or "")
    s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", ""):gsub("\t", " ")
    return s
end

local function clean_name(s)
    s = tostring(s or ""):gsub("[\t\r\n|]", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

local ALIAS_SPAWNER = {
    [40401] = 11150, -- 同 resourceId 650120（震雷果徒手采集变体）
    [40402] = 11170, -- 同 resourceId 650140（余烬菇徒手采集变体）
    [40403] = 10650, -- 同 resourceId 650290（矿石变体）
    [40405] = 10660, -- 同 resourceId 650310（矿石变体）
}

local NAME_QUERY_BODY = [[
local wanted_set = {}
for _, id in ipairs(wanted) do wanted_set[id] = true end

local function read_name(row)
    if not row then return "" end
    local ok, v = pcall(function() return row.name end)
    if ok and v ~= nil then
        if type(v) == "string" and v ~= "" then return v end
        local ok2, v2 = pcall(function() return v.value end)
        if ok2 and type(v2) == "string" and v2 ~= "" then return v2 end
    end
    return ""
end

local names = {}
local best_meta = {} -- [sp] = {cnt = spawnerId.Count, t = type, cid = cid}
pcall(function()
    local ct = CS.Azur.Gameplay.Table.TDWorldCollectingTable
    if not ct or not ct.GetInstance then return end
    local inst = ct.GetInstance(false)
    if not inst or not inst.GetKeysEnumerator then return end
    local it = inst:GetKeysEnumerator()
    while it:MoveNext() do
        local cid = tonumber(it.Current)
        if cid and cid > 0 then
            local row = ct.GetData(cid, false)
            if row then
                local cname = read_name(row)
                local sps = row.spawnerId
                local ok_t, rtype = pcall(function() return tonumber(row.type) or 99 end)
                local t = (ok_t and rtype) or 99
                if cname ~= "" and sps then
                    local ok_c, cnt = pcall(function() return sps.Count end)
                    if ok_c and type(cnt) == "number" and cnt > 0 then
                        for i = 0, cnt - 1 do
                            local sp = tonumber(sps[i])
                            if sp and wanted_set[sp] then
                                local prev = best_meta[sp]
                                local better = false
                                if not prev then
                                    better = true
                                elseif cnt ~= prev.cnt then
                                    -- 优先选择关联 spawner 更少的专属本体条目（防止纤维/软木等副产物大杂烩抢占月麻等专属名称）
                                    better = cnt < prev.cnt
                                elseif t ~= prev.t then
                                    better = t < prev.t
                                else
                                    better = cid < prev.cid
                                end
                                if better then
                                    names[sp] = cname
                                    best_meta[sp] = {cnt = cnt, t = t, cid = cid}
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    pcall(function() it:Dispose() end)
end)

pcall(function()
    local st = CS.Azur.Gameplay.Table.TDWorldSpawnerTable
    if not st or not st.GetData then return end
    local function get_row(sp)
        local ok_r, row = pcall(st.GetData, sp, false)
        if not ok_r or not row then ok_r, row = pcall(st.GetData, sp) end
        return ok_r and row or nil
    end
    local function read_res_id(row)
        if not row then return 0 end
        local ok, v = pcall(function() return row.resourceId or row.ResourceId end)
        if ok and type(v) == "number" and v > 0 then return math.floor(v) end
        return 0
    end
    local function is_valid_label(s)
        if type(s) ~= "string" or s == "" then return false end
        if s:match("^%d+$") then return false end
        return true
    end

    local res_names = {}
    local rows_cache = {}
    for _, sp in ipairs(wanted) do
        local row = get_row(sp)
        rows_cache[sp] = row
        if row then
            local rid = read_res_id(row)
            if names[sp] and is_valid_label(names[sp]) then
                if rid > 0 and not res_names[rid] then res_names[rid] = names[sp] end
            else
                local sname = read_name(row)
                if is_valid_label(sname) then
                    names[sp] = sname
                    if rid > 0 and not res_names[rid] then res_names[rid] = sname end
                end
            end
        end
    end

    for _, sp in ipairs(wanted) do
        if not is_valid_label(names[sp]) then
            local row = rows_cache[sp]
            local rid = read_res_id(row)
            if rid > 0 and res_names[rid] then
                names[sp] = res_names[rid]
            end
        end
    end
end)

local out = {}
for _, sp in ipairs(wanted) do
    local n = names[sp]
    if n and n ~= "" then
        out[#out + 1] = tostring(sp) .. "\t" .. tostring(n):gsub("[\t\r\n]", " ")
    end
end
return table.concat(out, "\n")
]]

local function build_name_query_script()
    local ids = {}
    local spawners = targets.gather_spawners()
    for sp in pairs(spawners) do
        ids[#ids + 1] = sp
    end
    table.sort(ids)
    return "local wanted = {" .. table.concat(ids, ",") .. "}\n" .. NAME_QUERY_BODY
end

local function ensure_global_names(scene)
    if global_names_loaded then return true end
    local g = scene and scene.g
    if not g then return false end
    if not scene.query_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        local player = manager and g.invoke(manager, "get_PlayerManager", none)
        scene.query_env = player and g.get(player, "luaEnv")
    end
    if not scene.query_env then return false end

    local source = build_name_query_script()
    local ok, values = pcall(g.invoke, scene.query_env, "DoString", script_args, source, "@KogyokuWorld/catalog", nil)
    if not ok or not values then return false end
    local ok_r, raw = pcall(g.invoke, values, "GetValue", int_arg, 0)
    if not ok_r or type(raw) ~= "string" then return false end

    local spawners = targets.gather_spawners()
    for line in raw:gmatch("[^\n]+") do
        local sid_str, nm = line:match("^(%d+)\t(.+)$")
        local sid = tonumber(sid_str)
        nm = clean_name(nm)
        if sid and nm ~= "" and spawners[sid] then
            spawner_to_name[sid] = nm
        end
    end

    -- 先按同模型别名继承本体本地化名称，再兜底
    for sid, alias_id in pairs(ALIAS_SPAWNER) do
        if (not spawner_to_name[sid] or spawner_to_name[sid] == "") and spawner_to_name[alias_id] then
            spawner_to_name[sid] = spawner_to_name[alias_id]
        end
    end

    -- 先按各分类收集原始名称集合，再按 OWNER_PRIORITY 确定每个同名物资的唯一归属大类，避免跨大类重复
    local raw_by_cat = {
        gather_items = {},
        gather_trees = {},
        gather_mining = {},
        gather_attack = {},
        gather_shrubs = {},
    }
    for sid, res in pairs(spawners) do
        local nm = spawner_to_name[sid]
        if not nm or nm == "" then
            nm = "采集点 #" .. tostring(sid)
            spawner_to_name[sid] = nm
        end
        local rb = raw_by_cat[res.category]
        if rb then rb[nm] = true end
    end

    name_owner_cat = {}
    for _, cid in ipairs(OWNER_PRIORITY) do
        local rb = raw_by_cat[cid]
        local bucket = cat_all_names[cid]
        if rb and bucket then
            for nm in pairs(rb) do
                if not name_owner_cat[nm] then
                    name_owner_cat[nm] = cid
                    bucket[nm] = true
                end
            end
        end
    end

    global_names_loaded = true
    return true
end

function M.spawner_name(spawner_id)
    if not spawner_id then return nil end
    return spawner_to_name[spawner_id]
end

function M.ready()
    return global_names_loaded
end

-- 供点位导出等功能按需触发物资名称表加载（仅首次真正读取游戏表）。
function M.ensure_names(scene)
    if not global_names_loaded then
        if not scene then return false end
        ensure_global_names(scene)
    end
    return global_names_loaded
end

function M.parse_selection(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local set = {}
    local any = false
    for part in raw:gmatch("[^,\r\n]+") do
        local s = clean_name(part)
        if s ~= "" then
            set[s] = true
            any = true
        end
    end
    return any and set or nil
end

function M.matches_selection(selected_set, spawner_id)
    if not selected_set or not spawner_id then return false end
    local nm = spawner_to_name[spawner_id]
    if nm and selected_set[nm] then return true end
    if selected_set[tostring(spawner_id)] then return true end
    return false
end

local function publish(ctx, map_id, counts)
    if not ctx or type(ctx.write_state) ~= "function" then return end
    local group_parts = {}
    for _, meta in ipairs(CAT_ORDER) do
        local all_names = cat_all_names[meta.id] or {}
        local cur_counts = counts[meta.id] or {}
        local merged = {}
        for nm in pairs(all_names) do merged[nm] = cur_counts[nm] or 0 end
        for nm, cnt in pairs(cur_counts) do merged[nm] = cnt end

        local list = {}
        for nm, cnt in pairs(merged) do
            list[#list + 1] = {
                name = nm,
                count = cnt,
                rank = (meta.id == "gather_items") and plantable_rank(nm) or 4,
            }
        end
        table.sort(list, function(a, b)
            if a.rank ~= b.rank then return a.rank < b.rank end
            if (a.count > 0) ~= (b.count > 0) then return a.count > 0 end
            if a.count ~= b.count then return a.count > b.count end
            return a.name < b.name
        end)

        local item_parts = {}
        for _, it in ipairs(list) do
            local esc = json_escape(it.name)
            local meta_txt = it.count > 0 and ("剩余 %d 处"):format(it.count) or "其他地图"
            item_parts[#item_parts + 1] = ('{"id":"%s","label":"%s","meta":"%s"}'):format(esc, esc, meta_txt)
        end
        group_parts[#group_parts + 1] = ('{"id":"%s","name":"%s","items":[%s]}'):format(
            meta.id, json_escape(meta.name), table.concat(item_parts, ",")
        )
    end

    local mname = MAP_NAMES[map_id] or ("地图 " .. tostring(map_id or 0))
    local json = ('{"schema":1,"map_name":"%s","groups":[%s]}'):format(
        json_escape(mname), table.concat(group_parts, ",")
    )
    pcall(ctx.write_state, "catalog.json", json)
end

function M.new()
    return {map_id = nil, scan = nil, published_map = nil}
end

function M.invalidate(st)
    if not st then return end
    st.scan = nil
    st.published_map = nil
end

-- 分帧刷新当前地图物资目录（单帧最多处理 64 个点，绝不超预算）
function M.step(st, ctx, scene)
    if not st or not scene or not scene.map_id then return end
    if st.map_id ~= scene.map_id then
        st.map_id = scene.map_id
        st.scan = nil
        st.published_map = nil
    end
    if st.published_map == scene.map_id then return end

    if not global_names_loaded then
        ensure_global_names(scene)
        return
    end

    local g = scene.g
    if not st.scan then
        local service = g.get(g.invoke(scene.world, "get_service", none), "map")
        if not service or g.get(service, "m_ScenePrepared") ~= true then return end
        local ids = g.invoke(service, "GetObjectsIdByType", obj_type_arg, resource_type)
        local count = ids and g.invoke(ids, "get_Count", none) or 0
        local tbl = scene.worldmap_table or g.find("Azur.Gameplay.Table", "TDWorldmapTable")
        scene.worldmap_table = tbl
        st.scan = {
            service = service,
            table = tbl,
            ids = ids,
            index = 0,
            count = count,
            counts = {
                gather_items = {},
                gather_trees = {},
                gather_mining = {},
                gather_attack = {},
                gather_shrubs = {},
            },
        }
        return
    end

    local scan = st.scan
    local limit = math.min(scan.index + 64, scan.count)
    local two_ints = {"System.Int32", "System.Int32"}
    local ok_w, world_mod = pcall(require, "world")
    local cooled_fn = ok_w and world_mod and world_mod.is_gather_cooled
    for i = scan.index, limit - 1 do
        local id = g.invoke(scan.ids, "get_Item", int_arg, i)
        if id then
            local state = g.invoke(scan.service, "GetObjectCompleteState", int_arg, id)
            local done = state == 2 or g.invoke(scan.service, "IsObjectComplete", int_arg, id) == true
            if not done and state == 1 and not (cooled_fn and cooled_fn(scene, id)) then
                local row = scan.table and g.invoke(scan.table, "GetDataNullable", two_ints, id, scene.map_id)
                local sp = row and g.invoke(row, "get_spawnerId", none)
                local res = sp and targets.gather_resource(sp)
                if res then
                    local nm = spawner_to_name[sp]
                    local owner_cat = nm and (name_owner_cat[nm] or res.category)
                    local b = owner_cat and scan.counts[owner_cat]
                    if b then b[nm] = (b[nm] or 0) + 1 end
                end
            end
        end
    end
    scan.index = limit
    if limit >= scan.count then
        publish(ctx, scene.map_id, scan.counts)
        st.scan = nil
        st.published_map = scene.map_id
    end
end

return M
