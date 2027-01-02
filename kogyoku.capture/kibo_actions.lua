local world = require("grind_world")
local targets = require("grind_targets")
local collect_actions = require("grind_move")
local placement = collect_actions
local planner = require("planner")
local M = {}

local CFG = {
    none = {},
    int_arg = {"System.Int32"},
    uint_arg = {"System.UInt32"},
    two_ints = {"System.Int32", "System.Int32"},
    bool_arg = {"System.Boolean"},
    str_arg = {"System.String"},
    obj_type_arg = {"Lens.Gameplay.Modules.Azur.EWorldObjectType"},
    int_obj_type_arg = {"System.Int32", "Lens.Gameplay.Modules.Azur.EWorldObjectType"},
    script_args = {"System.String", "System.String", "XLua.LuaTable"},
    inject_sig = {
        "System.Int32", "System.Int32", "System.Int32", "System.Int32",
        "Lens.Gameplay.Modules.BigWorld.AddElementStruct",
        "CustomBattleVerifyInfo",
        "System.Collections.Generic.List<Protocal.Cs.AttributeEntry>",
        "System.Int32",
        "System.Collections.Generic.List<Protocal.Cs.BattleLinkNode>",
        "System.Int32", "System.UInt64", "System.Int32"
    },
    hit_monster_sig = {"Lens.Gameplay.Modules.BigWorld.EntityHandle", "System.Int32", "System.UInt32"},
    handle_arg = {"Lens.Gameplay.Modules.BigWorld.EntityHandle"},
    refund_sig = {"System.Int32", "System.UInt32"},
    reject_sig = {"Lens.Gameplay.Modules.BigWorld.MonsterData"},
    catch_type_sig = {"Lens.Gameplay.Modules.BigWorld.MonsterData.ECatchType"},
    array_args = {"System.Type", "System.Int32"},
    unit_array = {"Azur.Gameplay.Units.World.WorldUnit[]", "System.Int32"},

    fixed_enemies_type = 50,
    random_enemies_type = 51,
    boss_spawner_id = 99013,
    affix_boss_type = 53, -- EWorldObjectType.AffixBoss (未知气息·头目)
    mythical_spawner_id = 99015,
    mythical_kibo_objects = {[100] = 200940, [101] = 200281},
    boss_enemy_type = 1,
    camp_monster = 1,
    camp_player = 2,
    camp_neutral = 3,
    camp_monster2 = 7,
    camp_other_player = 8,
    purple_card_quality = 3,
    gold_card_quality = 4,
    starshine_card_id = 1000091,
    starshine_ball_type = 10,
    catch_reject_none = 0,
    catch_reject_hp_above = 4,
    catch_reject_mythical_limit = 6,
    aoi_oor_exclude = 3,
    aoi_oor_disappear = 4,

    scan_batch = 20,
    max_probe_per_call = 8,
    default_max_burst_hits = 12,
    damage_text_limit = 20,
    burst_time_budget = 0.032,
    weaken_time_budget = 0.030,
    preload_time_budget = 0.015,
    flush_every_hits = 15,
    recovery_batch_hits = 4,
    nearby_inspect_cap = 8,
    nearby_handle_cap = 48,
    nearby_inspect_budget = 0.012,
    pet_box_cache_ttl = 15,
    catch_state_key = "__AzurLua_KogyokuCapture_KiboCatch",
    diff_state_key = "__AzurLua_KogyokuCapture_WorldDiff",
    diff_popup_pages = {
        "PageWorldLevelChange",
        "PageWorldMapLvDifficultyChange",
        "pageWorldLevelChange",
        "pageWorldMapLvDifficultyChange",
        "pageHeroFavorabilityLevelUp",
        "pagePlayerLevelUp",
        "PageHomeLevelUp",
        "pageSystemUnlock",
    },
    sys_type_arg = {"System.Type"},
}

M.boss_approach_range = 8
M.kill_burst_hits = 16
M.kill_range = 50

local U = {}

local function find_class(scene, key, ns, name)
    local cached = scene[key]
    if cached ~= nil then return cached or nil end
    local g = scene.g
    if not g or not g.find then return nil end
    cached = g.find(ns, name)
    scene[key] = cached or false
    return cached
end

local function run_game_lua(scene, source, name)
    local g = scene.g
    if not scene.collect_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        scene.collect_env = assert(g.get(g.invoke(manager, "get_PlayerManager", CFG.none), "luaEnv"))
    end
    local values = g.invoke(scene.collect_env, "DoString", CFG.script_args, source, name, nil)
    return g.invoke(values, "GetValue", CFG.int_arg, 0), values
end

local function read_elements(g, tde)
    local ok_l, list = pcall(g.invoke, tde, "GetElement", CFG.none)
    if not ok_l or not list then return {} end
    local count = g.invoke(list, "get_Count", CFG.none) or 0
    local out = {}
    for i = 0, count - 1 do
        out[#out + 1] = g.invoke(list, "get_Item", CFG.int_arg, i)
    end
    return out
end

function U.catchable_pet_id(g, tde)
    if g.invoke(tde, "CanCatchPet", CFG.none) ~= true then return nil end
    local pet_id = g.invoke(tde, "get_petId", CFG.none)
    if type(pet_id) == "number" and pet_id > 0 then return pet_id end
end

function U.should_kill_info(einfo, options)
    if options.pet_ids and not options.pet_ids[einfo.pet_id] then return false end
    if einfo.is_boss then return options.kill_boss ~= false end
    return options.pet_ids ~= nil or targets.kibo_element_match(einfo.elements, options.elements)
end

local function read_enemy_name(g, tde)
    if not tde then return nil end
    local ok_ls, ls = pcall(g.invoke, tde, "get_name", CFG.none)
    if ok_ls and ls then
        if type(ls) == "string" and ls ~= "" then return ls end
        local ok_v, val = pcall(g.invoke, ls, "get_value", CFG.none)
        if ok_v and type(val) == "string" and val ~= "" then return val end
        local s = tostring(ls)
        if s ~= "" and not s:find("LangString", 1, true) then return s end
    end
    return nil
end

-- Static config tables (TDWorldmapTable / TDWorldEnemyGroupTable / TDEnemyTable) are immutable
-- design data. Caching decoded fields as plain Lua tables on scene avoids re-boxing C# rows,
-- Vector3 structs, element lists, and LangStrings across repeated scans and inspections.
local function get_enemy_info(scene, enemy_table, enemy_id)
    if not enemy_id or enemy_id <= 0 or not enemy_table then return nil end
    local cache = scene.kibo_enemy_cache
    if not cache then
        cache = {}
        scene.kibo_enemy_cache = cache
    end
    local cached = cache[enemy_id]
    if cached ~= nil then return cached or nil end
    local g = scene.g
    local ok_e, tde = pcall(g.invoke, enemy_table, "GetData", CFG.int_arg, enemy_id)
    if not ok_e or not tde then
        -- Table rows can be unavailable during area streaming. Retry on the next inspection.
        return nil
    end
    local et = g.invoke(tde, "get_enemyType", CFG.none) or 3
    -- 仅在 CanCatchPet 明确返回 boolean（且可抓时 petId > 0）时才缓存，避免冷启动流式加载瞬态空值永久投毒缓存。
    local ok_cc, catchable = pcall(g.invoke, tde, "CanCatchPet", CFG.none)
    if not ok_cc or type(catchable) ~= "boolean" then return nil end
    local pet_id
    if catchable then
        local ok_pid, pid = pcall(g.invoke, tde, "get_petId", CFG.none)
        if not ok_pid or type(pid) ~= "number" or not (pid > 0) then return nil end
        pet_id = pid
    end
    local info = {
        is_kibo = catchable,
        pet_id = pet_id,
        enemy_type = et,
        is_boss = et == CFG.boss_enemy_type,
        elements = read_elements(g, tde),
        name = read_enemy_name(g, tde)
    }
    if info.is_boss then
        local ok_hp, threshold = pcall(g.invoke, tde, "get_catchHp", CFG.none)
        if ok_hp and type(threshold) == "number" and threshold > 0 and threshold < 10000 then
            info.catch_ratio = threshold / 10000
        end
    end
    cache[enemy_id] = info
    return info
end

local function get_group_enemies(scene, group_table, group_id, affix)
    if not group_id or group_id <= 0 or not group_table then return nil end
    local cache = scene.kibo_group_cache
    if not cache then
        cache = {}
        scene.kibo_group_cache = cache
    end
    -- Affix bosses use enemy pack IDs. GetConfigId on the spawned member
    -- already returns the underlying enemy ID, so decode only the group table.
    local key = affix and -group_id or group_id
    local cached = cache[key]
    if cached ~= nil then return cached or nil end
    local g = scene.g
    local ok_gr, grow = pcall(g.invoke, group_table, "GetData", CFG.int_arg, group_id)
    local elist = ok_gr and grow and g.invoke(grow, "GetEnemyList", CFG.none)
    local ecnt = elist and g.invoke(elist, "get_Count", CFG.none) or 0
    -- 表数据未就绪时切勿缓存 false，留待下次扫描重试。
    if ecnt <= 0 then return nil end
    local packs = affix and find_class(scene, "kibo_pack_table", "Azur.Gameplay.Table", "TDEnemyPackTable")
    local out, complete = {}, true
    for i = 0, ecnt - 1 do
        local id = g.invoke(elist, "get_Item", CFG.int_arg, i)
        if type(id) ~= "number" or id <= 0 then
            id, complete = 0, false
        elseif affix then
            local pack = packs and g.invoke(packs, "GetData", CFG.int_arg, id)
            if not pack or g.invoke(pack, "get_id", CFG.none) ~= id then return nil end
            id = g.invoke(pack, "get_enemyId", CFG.none)
            if not id or id <= 0 then return nil end
        end
        out[i + 1] = id
    end
    if complete then cache[key] = out end
    return out
end

function U.is_mythical_group(map_id, wmid, spawner_id)
    return (wmid ~= nil and wmid == CFG.mythical_kibo_objects[map_id]) or spawner_id == CFG.mythical_spawner_id
end

function U.resolve_monster(g, mem)
    if not mem then return nil, nil end
    local h = g.invoke(mem, "get_monsterEntity", CFG.none)
    if not h then return nil, nil end
    if tostring(h) == "Lens.Gameplay.Modules.BigWorld.EntityHandle" then
        if g.invoke(h, "IsValid", CFG.none) ~= true then return nil, nil end
        return g.invoke(h, "get_entity", CFG.none), h
    end
    local ok_bh, bh = pcall(g.invoke, h, "get_BindHandle", CFG.none)
    return h, ok_bh and bh or nil
end

function U.member_aoi_state(scene, mem)
    local g = scene.g
    local ok_sid, sid = pcall(g.invoke, mem, "get_AOIItemSID", CFG.none)
    if not ok_sid or type(sid) ~= "number" or sid <= 0 then return "unknown" end
    local ok_aoi, aoi = pcall(g.invoke, scene.world, "get_AOI", CFG.none)
    if not ok_aoi or not aoi or g.invoke(aoi, "IsAOIPause", CFG.none) or g.get(aoi, "m_IsInLoading") then return "unknown" end
    local ok_it, item = pcall(g.invoke, aoi, "GetAOIItem", CFG.int_arg, sid)
    if not ok_it or not item then return "unknown" end
    if g.get(item, "m_ExcludeFlag") == true or g.get(item, "m_IsBlockByCond") == true then return "excluded" end
    local ok_oor, oor = pcall(g.get, item, "m_OutOfRangeReason")
    if ok_oor and (oor == CFG.aoi_oor_exclude or oor == CFG.aoi_oor_disappear) then return "excluded" end
    local ok_fit, fit = pcall(g.invoke, item, "IsAppearCondFit", CFG.none)
    if ok_fit and fit == false then return "excluded" end
    local ok_inr, in_range = pcall(g.get, item, "m_IsInRange")
    if ok_inr and in_range == false then return "out_of_range", item end
    return "in_range", item
end

function U.valid_pos(g, pos)
    if not pos then return nil end
    local ok_x, x = pcall(g.get, pos, "x")
    local ok_y, y = pcall(g.get, pos, "y")
    local ok_z, z = pcall(g.get, pos, "z")
    if not (ok_x and ok_y and ok_z) then return nil end
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
    if x ~= x or y ~= y or z ~= z then return nil end
    if math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return nil end
    if x * x + y * y + z * z < 0.01 then return nil end
    return pos
end

-- Chasing enemies can be far from the spawn slot reported by EnemyUnit.
function U.monster_position(g, data, mem)
    local ok, pos = pcall(g.invoke, data, "GetPosition", CFG.none)
    if ok and U.valid_pos(g, pos) then return pos end
    if not mem then return nil end
    ok, pos = pcall(g.invoke, mem, "GetPosition", CFG.none)
    return ok and U.valid_pos(g, pos) or nil
end

function U.in_kill_range(g, origin, x, y, z, radius)
    local dx, dy, dz = x - g.get(origin, "x"), y - g.get(origin, "y"), z - g.get(origin, "z")
    return dx * dx + dy * dy + dz * dz <= (radius or M.kill_range) ^ 2
end

-- A queued target may have moved since the initial range scan.
function M.still_in_kill_range(scene, member)
    local g = scene.g
    local origin = world.player(scene)
    local pos = U.monster_position(g, member.data, member.mem)
    return origin and pos and U.in_kill_range(g, origin, g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"))
end

function U.world_map_missing_or_filtered(scene, id, skip_exist_check)
    if not id then return false end
    local g = scene.g
    local ok_aoi, aoi = pcall(g.invoke, scene.world, "get_AOI", CFG.none)
    if ok_aoi and aoi then
        local ok_p, paused = pcall(g.invoke, aoi, "IsAOIPause", CFG.none)
        local ok_il, in_loading = pcall(g.get, aoi, "m_IsInLoading")
        if (ok_p and paused == true) or (ok_il and in_loading == true) then return false end
    end
    local ok_m, manager = pcall(g.invoke, scene.world, "get_WorldMapMgr", CFG.none)
    if not ok_m or not manager then return false end
    local ok_f, filtered = pcall(g.get, manager, "m_FilteredOutIds")
    if ok_f and filtered then
        local ok_fc, is_filtered = pcall(g.invoke, filtered, "Contains", CFG.int_arg, id)
        if ok_fc and is_filtered == true then return true end
    end
    -- 冷启动尚未收到服务端 ObjectServerData 的远处点位尚未在 WorldMapMgr 中建档，
    -- 此时 IsWorldMapExist 必然返回 false；不能据此误杀未同步静态点位。
    if skip_exist_check then return false end
    local ok_u, units = pcall(g.get, manager, "m_AllWorldMapUnits")
    local ok_bd, brief_dict = pcall(g.get, manager, "m_WorldMapId2BriefIdDict")
    local u_cnt = ok_u and units and select(2, pcall(g.invoke, units, "get_Count", CFG.none))
    local b_cnt = ok_bd and brief_dict and select(2, pcall(g.invoke, brief_dict, "get_Count", CFG.none))
    if (type(u_cnt) == "number" and u_cnt > 0) or (type(b_cnt) == "number" and b_cnt > 0) then
        local ok_ex, exists = pcall(g.invoke, manager, "IsWorldMapExist", CFG.int_arg, id)
        if ok_ex and exists == false then return true end
    end
    return false
end

function U.read_exclude_ranges(scene)
    local ranges = {}
    local g = scene.g
    local ok_aoi, aoi = pcall(g.invoke, scene.world, "get_AOI", CFG.none)
    if not ok_aoi or not aoi then return ranges end
    local ok_qt, qt = pcall(g.get, aoi, "m_AOIQuadTree")
    if not ok_qt or not qt then return ranges end
    local ok_dict, dict = pcall(g.get, qt, "m_ExcludeRangeDict")
    if not ok_dict or not dict then return ranges end
    local ok_keys, keys = pcall(g.invoke, dict, "get_Keys", CFG.none)
    if not ok_keys or not keys then return ranges end
    local ok_en, en = pcall(g.invoke, keys, "GetEnumerator", CFG.none)
    if not ok_en or not en then return ranges end
    while true do
        local ok_next, has_next = pcall(g.invoke, en, "MoveNext", CFG.none)
        if not ok_next or has_next ~= true then break end
        local ok_k, key = pcall(g.invoke, en, "get_Current", CFG.none)
        local ok_v, entry
        if ok_k and key ~= nil then
            ok_v, entry = pcall(g.invoke, dict, "get_Item", CFG.int_arg, key)
        end
        if ok_v and entry then
            local ok_et, ex_type = pcall(g.get, entry, "excludeType")
            local ok_em, ex_mode = pcall(g.get, entry, "excludeMode")
            local ok_tid, type_id = pcall(g.get, entry, "typeId")
            local ok_h, height = pcall(g.get, entry, "height")
            local ok_b, bounds = pcall(g.get, entry, "bounds")
            if ok_et and type(ex_type) == "number" and ex_type > 0
                and ok_em and ex_mode == 0 and ok_tid and type_id == -1
                and ok_h and type(height) == "number" and height > 0
                and ok_b and bounds then
                local ok_min, bmin = pcall(g.get, bounds, "min")
                local ok_max, bmax = pcall(g.get, bounds, "max")
                local ok_y, cy = pcall(g.get, bounds, "m_Y")
                local ok_rng, range = pcall(g.get, bounds, "range")
                if ok_min and bmin and ok_max and bmax and ok_y and type(cy) == "number" then
                    local minx, minz = g.get(bmin, "x"), g.get(bmin, "y")
                    local maxx, maxz = g.get(bmax, "x"), g.get(bmax, "y")
                    if type(minx) == "number" and type(maxx) == "number"
                        and type(minz) == "number" and type(maxz) == "number" then
                        local radius = (ok_rng and type(range) == "number" and range > 0)
                            and range or ((maxx - minx) * 0.5)
                        if radius > 0 then
                            ranges[#ranges + 1] = {
                                cx = (minx + maxx) * 0.5, cy = cy, cz = (minz + maxz) * 0.5,
                                r2 = radius * radius, height = height
                            }
                        end
                    end
                end
            end
        end
    end
    return ranges
end

function U.point_in_exclude_ranges(ranges, x, y, z)
    if not ranges then return false end
    for i = 1, #ranges do
        local r = ranges[i]
        local dx, dz = x - r.cx, z - r.cz
        if dx * dx + dz * dz <= r.r2 and math.abs(y - r.cy) <= r.height then
            return true
        end
    end
    return false
end

local function get_worldmap_row(scene, worldmap_table, wmid)
    if not worldmap_table or not wmid then return nil end
    if scene.kibo_row_cache_map ~= scene.map_id then
        scene.kibo_row_cache = {}
        scene.kibo_row_cache_map = scene.map_id
    end
    local cache = scene.kibo_row_cache
    local cached = cache[wmid]
    if cached ~= nil then return cached or nil end
    local g = scene.g
    local row = g.invoke(worldmap_table, "GetDataNullable", CFG.two_ints, wmid, scene.map_id)
    if not row then return nil end
    local ok_area, area = pcall(g.invoke, row, "get_AreaId", CFG.none)
    local ok_exp, expand_id = pcall(g.invoke, row, "get_expandId", CFG.none)
    local ok_pos, rpos = pcall(g.invoke, row, "get_Position", CFG.none)
    rpos = ok_pos and U.valid_pos(g, rpos) or nil
    local info = {
        spawner_id = g.invoke(row, "get_spawnerId", CFG.none),
        area_id = (ok_area and type(area) == "number") and area or nil,
        expand_id = ok_exp and expand_id or nil,
        pos = rpos and {x = g.get(rpos, "x"), y = g.get(rpos, "y"), z = g.get(rpos, "z")} or false
    }
    -- 仅缓存字段完整的行（随机组 99012 或同时具备坐标与 expand_id 的固定组），防止瞬态残缺行污染缓存。
    if info.spawner_id and (info.spawner_id == 99012 or (info.pos and (info.expand_id or 0) > 0)) then
        cache[wmid] = info
    end
    return info
end

function U.resolve_group_position(scene, service, record, row_info, wmid, unit)
    local g = scene.g
    unit = unit or world.map_unit(scene, wmid)
    if unit then
        local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
        local mlist = ok_grp and grp and g.get(grp, "m_EnemyUnitList")
        local cnt = mlist and g.invoke(mlist, "get_Count", CFG.none) or 0
        local ppos = world.player(scene)
        local px, py, pz
        if ppos then
            px, py, pz = g.get(ppos, "x"), g.get(ppos, "y"), g.get(ppos, "z")
        end
        local best_x, best_y, best_z, best_d2
        for i = 0, cnt - 1 do
            local mem = g.invoke(mlist, "get_Item", CFG.int_arg, i)
            if mem and g.invoke(mem, "IsAlive", CFG.none) == true then
                local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", CFG.none)
                local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
                if not (ok_ds and dead_sync == true) and not (ok_rm and removing == true) then
                    local ok_p, pos = pcall(g.invoke, mem, "GetPosition", CFG.none)
                    pos = ok_p and U.valid_pos(g, pos) or nil
                    if pos then
                        local mx, my, mz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
                        if not px then return mx, my, mz end
                        local dx, dy, dz = mx - px, my - py, mz - pz
                        local d2 = dx * dx + dy * dy + dz * dz
                        if not best_d2 or d2 < best_d2 then
                            best_x, best_y, best_z, best_d2 = mx, my, mz, d2
                        end
                    end
                end
            end
        end
        if best_x then return best_x, best_y, best_z end
    end
    -- Note: GetDynamicData(wmid).pos is frequently (0,0,0) for unloaded enemy groups; valid_pos rejects (0,0,0)/NaN.
    local ok_dyn, dyn = pcall(g.invoke, service, "GetDynamicData", CFG.int_arg, wmid)
    if ok_dyn and dyn and g.get(dyn, "mapId") == scene.map_id then
        local pos = U.valid_pos(g, g.get(dyn, "pos"))
        if pos then return g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z") end
    end
    if record and g.get(record, "hasBornPositionSet") == true then
        local pos = U.valid_pos(g, g.get(record, "bornPosition"))
        if pos then return g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z") end
    end
    if row_info and row_info.pos then
        return row_info.pos.x, row_info.pos.y, row_info.pos.z
    end
end

local function append_ids(g, ids, out, seen)
    local cnt = ids and g.invoke(ids, "get_Count", CFG.none) or 0
    for i = 0, cnt - 1 do
        local id = g.invoke(ids, "get_Item", CFG.int_arg, i)
        if type(id) == "number" and id > 0 and not seen[id] then
            seen[id] = true
            out[#out + 1] = id
        end
    end
end

-- GetObjectsIdByType only indexes static rows. Copy the server's typed
-- dynamic list immediately, as the query buffer is shared between calls.
local function append_affix_bosses(g, service, out, seen)
    local server = g.get(service, "m_Server")
    if not server then return end
    local ids = g.invoke(server, "GetDynamicObjectsIdByType", CFG.obj_type_arg, CFG.affix_boss_type)
    append_ids(g, ids, out, seen)
end

function U.affix_group_id(scene, service, id)
    local g = scene.g
    local data = g.invoke(service, "GetDynamicData", CFG.int_arg, id)
    if data and g.get(data, "worldMapId") == id and g.get(data, "mapId") == scene.map_id then
        return g.get(data, "expandId")
    end
end

function M.begin_scan(scene)
    local g = scene.g
    local service = g.get(g.invoke(scene.world, "get_service", CFG.none), "map")
    if not service or g.get(service, "m_ScenePrepared") ~= true then return false end
    local ids, seen = {}, {}
    append_ids(g, g.invoke(service, "GetObjectsIdByType", CFG.obj_type_arg, CFG.fixed_enemies_type), ids, seen)
    local fixed_count = #ids
    append_ids(g, g.invoke(service, "GetObjectsIdByType", CFG.obj_type_arg, CFG.random_enemies_type), ids, seen)
    local static_count = #ids
    append_affix_bosses(g, service, ids, seen)
    scene.kibo_scan = {
        service = service,
        worldmap_table = find_class(scene, "worldmap_table", "Azur.Gameplay.Table", "TDWorldmapTable"),
        group_table = find_class(scene, "kibo_group_table", "Azur.Gameplay.Table", "TDWorldEnemyGroupTable"),
        enemy_table = find_class(scene, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable"),
        exclude_ranges = U.read_exclude_ranges(scene),
        ids = ids,
        id_set = seen,
        fixed_count = fixed_count,
        static_count = static_count,
        boss_ids = {},
        series_ids = {},
        index = 1,
        matches = {},
        specials = {},
        marker_specials = {},
        checked = {},
        active_count = 0,
        unconfirmed_count = 0,
        matched_count = 0,
        cooled_count = 0,
        cooled_due = nil,
        drops = {}
    }
    return true
end

local function scan_map_unit(scene, scan, wmid)
    local g = scene.g
    if scan.unit_dict == nil then
        local ok_m, manager = pcall(g.invoke, scene.world, "get_WorldMapMgr", CFG.none)
        local ok_u, dict = false, nil
        if ok_m and manager then ok_u, dict = pcall(g.get, manager, "m_AllWorldMapUnits") end
        scan.unit_dict = (ok_u and dict) or false
    end
    local units = scan.unit_dict
    if not units then return nil end
    local ok_h, has = pcall(g.invoke, units, "ContainsKey", CFG.int_arg, wmid)
    if not ok_h or has ~= true then return nil end
    local ok_g, unit = pcall(g.invoke, units, "get_Item", CFG.int_arg, wmid)
    if not ok_g or not unit then return nil end
    local ok_d, disposed = pcall(g.invoke, unit, "IsDispose", CFG.none)
    return (not ok_d or disposed ~= true) and unit or nil
end

function U.unit_has_special_hint(g, unit)
    local ok_us, us = pcall(g.get, unit, "m_SyncData")
    if ok_us and us then
        local ok_st, st = pcall(g.invoke, us, "get_SpecialType", CFG.none)
        if ok_st and type(st) == "number" and st >= 1 and st <= 5 then return true end
    end
    local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
    if ok_grp and grp then
        local ok_gst, gst = pcall(g.get, grp, "m_SpecialTypeParam")
        if ok_gst and type(gst) == "number" and gst >= 1 and gst <= 5 then return true end
    end
    return false
end

function U.read_unit_enemy_sync(g, unit)
    if not unit then return nil, nil, false, nil, nil end
    local ok_us, us = pcall(g.get, unit, "m_SyncData")
    if not ok_us or not us then return nil, nil, false, nil, nil end
    local us_class = tostring(us)
    local is_random = us_class == "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
    if not is_random and us_class ~= "Azur.Gameplay.World.Service.Map.EnemyGroupSync" then
        return nil, nil, false, nil, nil
    end
    local ok_v, uvis = pcall(g.invoke, us, "get_VisibleEnemies", CFG.none)
    local ucnt = (ok_v and uvis) and g.invoke(uvis, "get_Count", CFG.none) or nil
    if type(ucnt) ~= "number" then return nil, nil, false, nil, nil end
    return us, us_class, is_random, uvis, ucnt
end

local function bump_drop(scan, key)
    if scan and scan.drops then
        scan.drops[key] = (scan.drops[key] or 0) + 1
    end
end

local function read_record_next_refresh(g, record, now)
    if not g or not record then return nil end
    local ok, raw = pcall(g.get, record, "nextRefreshTime")
    local nt = ok and tonumber(raw) or 0
    if nt <= 0 then return nil end
    now = tonumber(now) or 0
    if now > 0 and (nt <= now or nt > now + 1800) then return nil end
    return math.floor(nt)
end

-- 只读获取指定点位在服务端 ObjectServerData 中的精确下次刷新时间（仅限普通刷新周期 <= 30 分钟）。
function M.read_point_next_refresh(scene, wmid, now)
    if not scene or not scene.g or not scene.world or not wmid then return nil end
    local g = scene.g
    local ok_r, root = pcall(g.invoke, scene.world, "get_service", CFG.none)
    local service = ok_r and root and g.get(root, "map")
    if not service then return nil end
    local ok_sd, record = pcall(g.invoke, service, "GetServerData", CFG.int_arg, wmid)
    if not ok_sd or not record then return nil end
    return read_record_next_refresh(g, record, now)
end

local function note_cooled(scan, due)
    if not scan or not due or due <= 0 then return end
    scan.cooled_count = (scan.cooled_count or 0) + 1
    if not scan.cooled_due or due < scan.cooled_due then
        scan.cooled_due = due
    end
end

local function row_matches_kill_options(scene, scan, wmid, options)
    if not options or not scan or not scan.worldmap_table or not scan.group_table or not scan.enemy_table then
        return false
    end
    local row = get_worldmap_row(scene, scan.worldmap_table, wmid)
    if not row or not row.expand_id or row.expand_id <= 0 then return false end
    if row.area_id ~= nil and row.area_id < 0 then return false end
    if U.is_mythical_group(scene.map_id, wmid, row.spawner_id) or row.spawner_id == 99012 then
        return false
    end
    local enemy_ids = get_group_enemies(scene, scan.group_table, row.expand_id, false)
    if not enemy_ids then return false end
    for i = 1, #enemy_ids do
        local einfo = get_enemy_info(scene, scan.enemy_table, enemy_ids[i])
        if einfo and einfo.is_kibo and U.should_kill_info(einfo, options) then
            return true
        end
    end
    return false
end

local function note_dead_respawn(scene, scan, wmid, record, options, affix)
    local respawn = options and options.respawn
    if affix or not respawn then return end
    local now = respawn.now and respawn.now() or 0
    local srv_due = record and read_record_next_refresh(scene.g, record, now) or nil
    if srv_due and respawn.on_server_due then
        respawn.on_server_due(scene.map_id, wmid, srv_due)
    end
    local due = srv_due or (respawn.get_due and respawn.get_due(scene.map_id, wmid))
    if due and row_matches_kill_options(scene, scan, wmid, options) then
        note_cooled(scan, due)
    end
end

local function evaluate_group_record(scene, scan, wmid, options, affix)
    local g = scene.g
    local service = scan.service
    if U.is_mythical_group(scene.map_id, wmid, nil) then return end
    -- checked: the group state is known, so a stale Special Kibo marker for it can be dropped.
    local function absent(rec)
        note_dead_respawn(scene, scan, wmid, rec, options, affix)
        scan.checked[wmid] = true
        if world.observe_caught_special then
            pcall(world.observe_caught_special, scene, wmid, nil, nil, nil)
        end
    end
    if g.invoke(service, "IsObjectActive", CFG.int_arg, wmid) ~= true then
        bump_drop(scan, "inactive")
        local ok_sd, rec = pcall(g.invoke, service, "GetServerData", CFG.int_arg, wmid)
        return absent(ok_sd and rec or nil)
    end
    if g.invoke(service, "IsObjectComplete", CFG.int_arg, wmid) ~= false then
        bump_drop(scan, "complete")
        local ok_sd, rec = pcall(g.invoke, service, "GetServerData", CFG.int_arg, wmid)
        return absent(ok_sd and rec or nil)
    end
    local record = g.invoke(service, "GetServerData", CFG.int_arg, wmid)
    local sync, sync_class, is_random, visible, vis_cnt
    local no_server_data = false
    local pre_unit = nil
    if record then
        if g.get(record, "mapId") ~= scene.map_id then bump_drop(scan, "map_diff"); return end
        if g.get(record, "active") ~= true or g.get(record, "complete") ~= false then
            bump_drop(scan, "rec_inact")
            return absent(record)
        end
        sync = g.get(record, "_syncData")
        if sync then
            sync_class = tostring(sync)
            is_random = sync_class == "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
            if not is_random and sync_class ~= "Azur.Gameplay.World.Service.Map.EnemyGroupSync" then
                bump_drop(scan, "sync_cls")
                return absent(record)
            end
            visible = g.invoke(sync, "get_VisibleEnemies", CFG.none)
            vis_cnt = visible and g.invoke(visible, "get_Count", CFG.none) or 0
            if vis_cnt <= 0 then bump_drop(scan, "vis0"); return absent(record) end
            scan.active_count = (scan.active_count or 0) + 1
        else
            -- record 存在但 _syncData 为空时，若本地 WorldUnit 已加载且带 m_SyncData 则回退读取，
            -- 避免眼皮底下的活怪因 _syncData 延迟或为空而被漏判。
            pre_unit = scan_map_unit(scene, scan, wmid)
            if pre_unit then
                local us, ucls, urand, uvis, ucnt = U.read_unit_enemy_sync(g, pre_unit)
                if us then
                    if ucnt <= 0 then bump_drop(scan, "uvis0"); return absent(record) end
                    sync, sync_class, is_random, visible, vis_cnt = us, ucls, urand, uvis, ucnt
                    scan.active_count = (scan.active_count or 0) + 1
                end
            end
        end
    else
        pre_unit = scan_map_unit(scene, scan, wmid)
        if pre_unit then
            local us, ucls, urand, uvis, ucnt = U.read_unit_enemy_sync(g, pre_unit)
            if us then
                if ucnt <= 0 then bump_drop(scan, "uvis0"); return absent(nil) end
                sync, sync_class, is_random, visible, vis_cnt = us, ucls, urand, uvis, ucnt
                scan.active_count = (scan.active_count or 0) + 1
            end
        end
    end

    local row_info = not affix and get_worldmap_row(scene, scan.worldmap_table, wmid)
    local spawner_id = row_info and row_info.spawner_id
    if U.is_mythical_group(scene.map_id, wmid, spawner_id) then return end
    if row_info and row_info.area_id ~= nil and row_info.area_id < 0 then bump_drop(scan, "area_neg"); return end

    if not sync then
        -- 进图冷启动时服务端仅同步角色周边区块的 ObjectServerData，远处静态固定点位 record 为 nil。
        -- 仅放行真正无 ObjectServerData（或本地 unit 已加载）的静态固定普通点位（排除随机组 99012 与 Boss），避免冷启动死锁。
        if (record and not pre_unit) or affix or not row_info or spawner_id == 99012 or spawner_id == CFG.boss_spawner_id then
            if record and not pre_unit then bump_drop(scan, "rec_nosync")
            elseif not affix and not row_info then bump_drop(scan, "no_row")
            elseif spawner_id == 99012 then bump_drop(scan, "rand_nosync")
            elseif spawner_id == CFG.boss_spawner_id then bump_drop(scan, "boss_nosync") end
            return
        end
        local ok_cs, cstate = pcall(g.invoke, service, "GetObjectCompleteState", CFG.int_arg, wmid)
        if ok_cs and cstate == 2 then bump_drop(scan, "cstate2"); return absent() end
        local ok_nc, need_create = pcall(g.invoke, service, "IsObjectNeedCreate", CFG.int_arg, wmid)
        if ok_nc and need_create == false then bump_drop(scan, "no_create"); return absent() end
        no_server_data = true
        scan.unconfirmed_count = (scan.unconfirmed_count or 0) + 1
    end

    local group_id
    if affix then
        if is_random then return end
        group_id = U.affix_group_id(scene, service, wmid)
    elseif is_random then
        group_id = g.invoke(sync, "RandomEnemyGroupId", CFG.none)
    elseif row_info then
        group_id = row_info.expand_id
    end
    if not group_id or group_id <= 0 or not scan.group_table or not scan.enemy_table then bump_drop(scan, "no_grp"); return end

    local enemy_ids = get_group_enemies(scene, scan.group_table, group_id, affix)
    local ecnt = enemy_ids and #enemy_ids or 0
    if ecnt <= 0 then bump_drop(scan, "no_en"); return end

    local sync_st = sync and (g.invoke(sync, "get_SpecialType", CFG.none) or 0) or 0
    local sync_si = sync and (g.invoke(sync, "get_SpecialIndex", CFG.none) or -1) or -1
    local has_catch, catch_boss = false, false
    local kill_count, boss_kill_count = 0, 0
    local wanted_slots = {}
    local group_specials = nil

    local slot_count = sync and vis_cnt or ecnt
    for j = 0, slot_count - 1 do
        local slot = sync and g.invoke(visible, "get_Item", CFG.int_arg, j) or j
        if type(slot) == "number" and slot >= 0 and slot < ecnt then
            local enemy_id = enemy_ids[slot + 1]
            local einfo = get_enemy_info(scene, scan.enemy_table, enemy_id)
            if einfo and einfo.is_kibo and (not affix or einfo.is_boss) and (sync or not einfo.is_boss) then
                local slot_st = (sync_st >= 1 and sync_st <= 5 and slot == sync_si) and sync_st or 0
                local action = targets.kibo_special_action(slot_st, options.keep_flash)
                local slot_boss = einfo.is_boss
                if slot_st >= 1 and slot_st <= 5 then
                    group_specials = group_specials or {}
                    group_specials[#group_specials + 1] = {
                        id = wmid,
                        slot = slot,
                        name = einfo.name or "奇波",
                        special_type = slot_st,
                        action = action,
                        is_boss = slot_boss
                    }
                end
                if action == "catch" then
                    wanted_slots[slot] = true
                    has_catch = true
                    if slot_boss then catch_boss = true end
                elseif action == "kill" and U.should_kill_info(einfo, options) then
                    wanted_slots[slot] = true
                    kill_count = kill_count + 1
                    if slot_boss then boss_kill_count = boss_kill_count + 1 end
                end
            end
        end
    end
    if U.world_map_missing_or_filtered(scene, wmid, no_server_data) then
        if kill_count > 0 or has_catch then bump_drop(scan, "wm_filt") end
        return
    end
    local unit = pre_unit or scan_map_unit(scene, scan, wmid)
    local synced_slot = (sync_st >= 1 and sync_st <= 5) and sync_si or nil
    local live_wanted, live_special, wanted_dead, wanted_caught, wanted_eid
    if unit and world.inspect_special_unit and (group_specials or synced_slot ~= nil or U.unit_has_special_hint(g, unit)) then
        local ok_l, w, ls, wd, wc, we = pcall(world.inspect_special_unit, scene, wmid, synced_slot, visible, unit, scan)
        if ok_l then live_wanted, live_special, wanted_dead, wanted_caught, wanted_eid = w, ls, wd, wc, we end
        if wanted_dead and wanted_caught and world.note_special_caught then
            pcall(world.note_special_caught, scene, wmid, synced_slot, wanted_eid)
        end
    end
    -- A respawned special member can carry its variant only on the loaded unit/member.
    if live_special and live_special.slot ~= nil and live_special.slot ~= synced_slot
        and live_special.slot >= 0 and live_special.slot < ecnt then
        local einfo = get_enemy_info(scene, scan.enemy_table, enemy_ids[live_special.slot + 1])
        if einfo and einfo.is_kibo then
            local action = targets.kibo_special_action(live_special.special_type, options.keep_flash)
            group_specials = group_specials or {}
            group_specials[#group_specials + 1] = {
                id = wmid,
                slot = live_special.slot,
                name = einfo.name or "奇波",
                special_type = live_special.special_type,
                action = action,
                is_boss = einfo.is_boss,
                from_live = true
            }
            -- The earlier server pass may have classified this very slot as
            -- an ordinary Boss. A different killable sibling must not promote it.
            if wanted_slots[live_special.slot] then
                kill_count = kill_count - 1
                if einfo.is_boss then boss_kill_count = boss_kill_count - 1 end
            end
            if action == "catch" then
                wanted_slots[live_special.slot] = true
                has_catch = true
                if einfo.is_boss then catch_boss = true end
            else
                wanted_slots[live_special.slot] = nil
            end
        end
    end
    scan.checked[wmid] = true
    if world.observe_caught_special then
        pcall(world.observe_caught_special, scene, wmid, record, sync, visible)
    end
    local gx, gy, gz, group_pos_done
    if group_specials then
        for _, sp in ipairs(group_specials) do
            local dead_synced = wanted_dead and not sp.from_live and sp.slot == synced_slot
            if not dead_synced then
                scan.specials[#scan.specials + 1] = sp
                local live = (live_wanted and live_wanted.slot == sp.slot and live_wanted)
                    or (live_special and live_special.slot == sp.slot and live_special) or nil
                local mx, my, mz
                if live and live.x then
                    mx, my, mz = live.x, live.y, live.z
                else
                    if not group_pos_done then
                        group_pos_done = true
                        gx, gy, gz = U.resolve_group_position(scene, service, record, row_info, wmid, unit)
                    end
                    mx, my, mz = gx, gy, gz
                end
                scan.marker_specials[#scan.marker_specials + 1] = {
                    id = wmid, slot = sp.slot, x = mx, y = my, z = mz,
                    entity_id = live and live.entity_id or nil,
                    from_live = sp.from_live
                }
            end
        end
    end
    local has_kill, has_boss_kill = kill_count > 0, boss_kill_count > 0
    if not has_catch and not has_kill then return end
    local is_boss = catch_boss or has_boss_kill

    local respawn = options and options.respawn
    if respawn then
        if no_server_data then
            if not has_catch and respawn.get_due then
                local due = respawn.get_due(scene.map_id, wmid)
                if due then
                    bump_drop(scan, "respawn_cd")
                    note_cooled(scan, due)
                    return
                end
            end
        elseif sync and respawn.on_alive then
            -- 服务端已同步到活怪时立即清除本地冷却记录，绝不误跳过已刷新的奇波。
            respawn.on_alive(scene.map_id, wmid)
        end
    end

    local has_loaded_entity = false
    if unit then
        local ok_gb, blocked = pcall(g.get, unit, "m_IsAOICreationBlockedByGroup")
        if ok_gb and blocked == true then bump_drop(scan, "unit_blk"); return end
        local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
        local mlist = ok_grp and grp and g.get(grp, "m_EnemyUnitList")
        local mcnt = mlist and g.invoke(mlist, "get_Count", CFG.none) or 0
        if mcnt > 0 then
            local any_alive, seen_slots = false, {}
            for i = 0, mcnt - 1 do
                local mem = g.invoke(mlist, "get_Item", CFG.int_arg, i)
                if mem then
                    local slot = g.invoke(mem, "get_ObjIndex", CFG.none)
                    if slot ~= nil then seen_slots[slot] = true end
                    local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", CFG.none)
                    local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
                    if not (ok_ds and dead_sync == true) and not (ok_rm and removing == true)
                        and (wanted_slots[slot] or g.invoke(mem, "IsAlive", CFG.none) == true) then
                        local ment = U.resolve_monster(g, mem)
                        if ment then
                            any_alive = true
                            has_loaded_entity = true
                        elseif U.member_aoi_state(scene, mem) ~= "excluded" then
                            any_alive = true
                        end
                    end
                end
            end
            if not any_alive then
                -- The local list may still be missing members advertised by VisibleEnemies.
                for slot in pairs(wanted_slots) do
                    if not seen_slots[slot] then any_alive = true; break end
                end
                if not any_alive then bump_drop(scan, "unit_dead"); return end
            end
        end
    end

    local x, y, z = U.resolve_group_position(scene, service, record, row_info, wmid, unit)
    if not x then bump_drop(scan, "no_pos"); return end
    if not has_catch and not is_boss and not has_loaded_entity
        and U.point_in_exclude_ranges(scan.exclude_ranges, x, y, z) then
        bump_drop(scan, "excl_rng")
        return
    end
    scan.matched_count = (scan.matched_count or 0) + 1
    scan.matches[wmid] = {
        id = wmid,
        kind = "kibo",
        x = x,
        y = y,
        z = z,
        has_catch = has_catch,
        has_kill = has_kill,
        has_boss_kill = has_boss_kill,
        affix_group_id = affix and group_id or nil,
        no_server_data = no_server_data or nil,
        wanted_slots = wanted_slots,
        is_boss = is_boss,
        special_type = sync_st,
        special_index = sync_si
    }
end

local function maybe_track_series_id(scene, scan, id, options)
    if not options or not options.pet_ids then return end
    if scan.series_ids[#scan.series_ids] == id then return end
    if scan.matches[id] and scan.matches[id].has_kill then
        scan.series_ids[#scan.series_ids + 1] = id
        return
    end
    local g = scene.g
    local row = get_worldmap_row(scene, scan.worldmap_table, id)
    if not row or not row.spawner_id or U.is_mythical_group(scene.map_id, id, row.spawner_id) then return end
    if row.area_id and row.area_id < 0 then return end
    local group_id = row.expand_id
    if not group_id or group_id <= 0 then return end
    local enemy_ids = get_group_enemies(scene, scan.group_table, group_id, false)
    if not enemy_ids then return end
    for _, eid in ipairs(enemy_ids) do
        local info = get_enemy_info(scene, scan.enemy_table, eid)
        if info and info.is_kibo and U.should_kill_info(info, options) then
            scan.series_ids[#scan.series_ids + 1] = id
            return
        end
    end
end

function M.scan_step(scene, options)
    local scan = scene.kibo_scan
    if not scan then return nil end
    local ids = scan.ids
    local limit = math.min(scan.index + CFG.scan_batch - 1, #ids)
    for i = scan.index, limit do
        if scene.frame and scene.frame.expired() then
            scan.index = i
            return nil
        end
        local id = ids[i]
        local affix = i > scan.static_count
        evaluate_group_record(scene, scan, id, options, affix)
        if options.pet_ids and not affix then
            maybe_track_series_id(scene, scan, id, options)
        end
        -- Keep inactive fixed spawns on the watch list too. Their first
        -- respawn can occur while we're still working through ordinary groups.
        if options.kill_boss and not affix then
            local entry = scan.matches[id]
            local row = i <= scan.fixed_count and get_worldmap_row(scene, scan.worldmap_table, id)
            if (entry and entry.is_boss) or (row and row.spawner_id == CFG.boss_spawner_id) then
                scan.boss_ids[#scan.boss_ids + 1] = id
            end
        end
    end
    scan.index = limit + 1
    if scan.index > #ids then
        local matches = scan.matches
        scene.kibo_scan = nil
        scene.kibo_boss_watch = {ids = scan.boss_ids, static_count = #scan.boss_ids, index = 1, map_id = scene.map_id}
        if scan.series_ids and #scan.series_ids > 0 then
            scene.kibo_boss_watch.series = {ids = scan.series_ids, index = 1}
        end
        scene.kibo_targets = matches
        scene.kibo_specials = scan.specials
        scene.kibo_scan_id_set = scan.id_set
        scene.kibo_nearby = nil
        scene.kibo_scan_stats = {
            total = #ids,
            active = scan.active_count or 0,
            unconfirmed = scan.unconfirmed_count or 0,
            matched = scan.matched_count or 0,
            cooled = scan.cooled_count or 0,
            special = #scan.specials,
            drops = scan.drops,
        }
        scene.kibo_cooled_due = scan.cooled_due
        scene.kibo_cooled_count = scan.cooled_count or 0
        scene.kibo_scan_generation = (scene.kibo_scan_generation or 0) + 1
        if world.collect_live_monster_specials then
            pcall(world.collect_live_monster_specials, scene, scan.marker_specials, scan)
        end
        if world.sync_special_kibo then
            pcall(world.sync_special_kibo, scene, scan.marker_specials, scan.checked)
        end
        return matches
    end
    return nil
end

-- 纯本地只读检查另一张大世界地图的匹配点位是否已全部处于刷新冷却中，避免双图重启时无意义来回切图。
function M.inspect_other_map_respawn(scene, target_map_id, options)
    local respawn = options and options.respawn
    if not scene or not scene.g or not scene.world or not target_map_id or not respawn or not respawn.get_due then
        return nil
    end
    local g = scene.g
    local ok_r, root = pcall(g.invoke, scene.world, "get_service", CFG.none)
    local service = ok_r and root and g.get(root, "map")
    if not service then return nil end
    local worldmap_table = find_class(scene, "worldmap_table", "Azur.Gameplay.Table", "TDWorldmapTable")
    local group_table = find_class(scene, "kibo_group_table", "Azur.Gameplay.Table", "TDWorldEnemyGroupTable")
    local enemy_table = find_class(scene, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable")
    if not worldmap_table or not group_table or not enemy_table then return nil end

    scene.kibo_other_rows = scene.kibo_other_rows or {}
    local rows = scene.kibo_other_rows[target_map_id]
    if not rows then
        local ok_ids, ids_arr = pcall(g.invoke, service, "GetObjectsIdByType", CFG.int_obj_type_arg, target_map_id, CFG.fixed_enemies_type)
        if not ok_ids or not ids_arr then return nil end
        local ids, seen = {}, {}
        append_ids(g, ids_arr, ids, seen)
        if #ids == 0 then return nil end
        rows = {}
        for i = 1, #ids do
            local id = ids[i]
            local ok_row, row = pcall(g.invoke, worldmap_table, "GetDataNullable", CFG.two_ints, id, target_map_id)
            if ok_row and row then
                local ok_sp, sp = pcall(g.invoke, row, "get_spawnerId", CFG.none)
                local ok_exp, exp_id = pcall(g.invoke, row, "get_expandId", CFG.none)
                local ok_area, area = pcall(g.invoke, row, "get_AreaId", CFG.none)
                local area_num = (ok_area and type(area) == "number") and area or nil
                if ok_sp and ok_exp and (exp_id or 0) > 0
                    and (not area_num or area_num >= 0)
                    and sp ~= 99012 and not U.is_mythical_group(target_map_id, id, sp) then
                    rows[#rows + 1] = { id = id, spawner_id = sp, expand_id = exp_id }
                end
            end
        end
        if #rows > 0 then
            scene.kibo_other_rows[target_map_id] = rows
        else
            return nil
        end
    end

    local total, cooled, min_due = 0, 0, nil
    for i = 1, #rows do
        local row = rows[i]
        local is_boss_row = row.spawner_id == CFG.boss_spawner_id
        if not is_boss_row or options.kill_boss ~= false then
            local enemy_ids = get_group_enemies(scene, group_table, row.expand_id, false)
            if enemy_ids then
                local matched, boss_enemy_id = false, nil
                for j = 1, #enemy_ids do
                    local eid = enemy_ids[j]
                    local einfo = get_enemy_info(scene, enemy_table, eid)
                    if einfo and einfo.is_kibo and U.should_kill_info(einfo, options) then
                        matched = true
                        if einfo.is_boss and not boss_enemy_id then boss_enemy_id = eid end
                    end
                end
                if matched then
                    local boss_exhausted = false
                    if is_boss_row and boss_enemy_id then
                        local ok_bc, used = pcall(g.invoke, service, "GetBossRefreshCount", CFG.two_ints, target_map_id, boss_enemy_id)
                        if ok_bc and type(used) == "number" and used >= 5 then
                            boss_exhausted = true
                        end
                    end
                    if not boss_exhausted then
                        total = total + 1
                        local due = respawn.get_due(target_map_id, row.id)
                        if due then
                            cooled = cooled + 1
                            if not min_due or due < min_due then
                                min_due = due
                            end
                        end
                    end
                end
            end
        end
    end
    return {
        total = total,
        cooled = cooled,
        all_cooled = total > 0 and cooled == total,
        min_due = min_due,
    }
end

-- 独立于全图重扫，每 0.5 秒分批抽查本图已知指定系列点位是否已提前刷新。
function M.refresh_series(scene, options, clock)
    local map_watch = scene.kibo_boss_watch
    local watch = map_watch and map_watch.series
    if not watch or map_watch.map_id ~= scene.map_id or not options or not options.pet_ids
        or clock < (watch.next_check or 0) or not scene.kibo_targets then return end
    local g = scene.g
    local root = g.invoke(scene.world, "get_service", CFG.none)
    local service = root and g.get(root, "map")
    if not service or g.get(service, "m_ScenePrepared") ~= true then return end
    local scan = {
        service = service, worldmap_table = scene.worldmap_table,
        group_table = scene.kibo_group_table, enemy_table = scene.kibo_enemy_table,
        exclude_ranges = U.read_exclude_ranges(scene),
        matches = {}, checked = {}, specials = {}, marker_specials = {}, drops = {}
    }
    local limit = math.min(watch.index + 3, #watch.ids)
    for i = watch.index, limit do
        if scene.frame and scene.frame.expired() then
            watch.index = i
            return
        end
        local id = watch.ids[i]
        if not scene.kibo_targets[id] then
            evaluate_group_record(scene, scan, id, options, false)
            local entry = scan.matches[id]
            -- 未同步的静态点位不能算确认刷新
            if entry and not entry.no_server_data then scene.kibo_targets[id] = entry end
        end
    end
    watch.index = limit + 1
    if watch.index > #watch.ids then
        watch.index, watch.next_check = 1, clock + 0.5
    end
end

-- 只读客户端本地 m_RemoteServerDataCache（绝不主动发起网络同步），
-- 检查目标大地图是否已有明确刷新且匹配当前筛选的可见怪组，用于双图轮替提前回访。
function M.has_remote_series_ready(scene, map_id, options)
    if not scene or not scene.g or not map_id or not options then return false end
    local ok, found = pcall(function()
        local g = scene.g
        local root = g.invoke(scene.world, "get_service", CFG.none)
        local service = root and g.get(root, "map")
        local maps = service and g.get(service, "m_RemoteServerDataCache")
        if not maps or g.invoke(maps, "ContainsKey", CFG.int_arg, map_id) ~= true then return false end
        local groups = g.invoke(maps, "get_Item", CFG.int_arg, map_id)
        if not groups then return false end
        local cnt = g.invoke(groups, "get_Count", CFG.none)
        if type(cnt) ~= "number" or cnt <= 0 then return false end
        local vals = g.invoke(groups, "get_Values", CFG.none)
        local enum = vals and g.invoke(vals, "GetEnumerator", CFG.none)
        if not enum then return false end
        local remote = {g = g, map_id = map_id}
        local wm_tbl = find_class(remote, "worldmap_table", "Azur.Gameplay.Table", "TDWorldmapTable")
        local grp_tbl = find_class(remote, "kibo_group_table", "Azur.Gameplay.Table", "TDWorldEnemyGroupTable")
        local en_tbl = find_class(remote, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable")
        if not (wm_tbl and grp_tbl and en_tbl) then return false end
        local checked = 0
        while checked < 256 and g.invoke(enum, "MoveNext", CFG.none) == true do
            checked = checked + 1
            if scene.frame and scene.frame.expired() then break end
            local record = g.invoke(enum, "get_Current", CFG.none)
            if record and g.get(record, "mapId") == map_id
                and g.get(record, "complete") == false and g.get(record, "active") == true then
                local id = g.get(record, "objectId")
                local sync = g.get(record, "_syncData")
                local sc = sync and tostring(sync)
                local is_rand = sc == "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
                if id and (is_rand or sc == "Azur.Gameplay.World.Service.Map.EnemyGroupSync") then
                    local vis = g.invoke(sync, "get_VisibleEnemies", CFG.none)
                    local vcnt = vis and g.invoke(vis, "get_Count", CFG.none)
                    if type(vcnt) == "number" and vcnt > 0 then
                        local row = get_worldmap_row(remote, wm_tbl, id)
                        if row and row.spawner_id and not U.is_mythical_group(map_id, id, row.spawner_id)
                            and not (row.area_id and row.area_id < 0)
                            and not (row.spawner_id == 99012 and not is_rand) then
                            local gid = is_rand and g.invoke(sync, "RandomEnemyGroupId", CFG.none) or row.expand_id
                            local ids = get_group_enemies(remote, grp_tbl, gid, false)
                            if ids and vcnt <= #ids then
                                local st = g.invoke(sync, "get_SpecialType", CFG.none) or 0
                                local si = g.invoke(sync, "get_SpecialIndex", CFG.none) or -1
                                for i = 0, vcnt - 1 do
                                    local slot = g.invoke(vis, "get_Item", CFG.int_arg, i)
                                    local einfo = slot and get_enemy_info(remote, en_tbl, ids[slot + 1])
                                    if einfo and einfo.is_kibo then
                                        local act = targets.kibo_special_action(slot == si and st or 0, options.keep_flash)
                                        if act == "catch" or (act == "kill" and U.should_kill_info(einfo, options)) then
                                            return true
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        return false
    end)
    return ok and found == true
end

-- Refresh only missing Boss groups between full scans. Reuse all server,
-- series and special checks, without replacing the current scan or its markers.
function M.refresh_bosses(scene, options, clock)
    local watch = scene.kibo_boss_watch
    if not options.kill_boss or not watch or watch.map_id ~= scene.map_id
        or clock < (watch.next_check or 0) or not scene.kibo_targets then return end
    local g = scene.g
    local root = g.invoke(scene.world, "get_service", CFG.none)
    local service = root and g.get(root, "map")
    if not service or g.get(service, "m_ScenePrepared") ~= true then return end
    if watch.index == 1 then
        -- Dynamic bosses respawn under new object IDs, even on a map with no fixed bosses.
        for i = #watch.ids, watch.static_count + 1, -1 do watch.ids[i] = nil end
        append_affix_bosses(g, service, watch.ids, {})
    end
    local scan = {
        service = service, worldmap_table = scene.worldmap_table,
        group_table = scene.kibo_group_table, enemy_table = scene.kibo_enemy_table,
        matches = {}, checked = {}, specials = {}, marker_specials = {}
    }
    local limit = math.min(watch.index + 3, #watch.ids)
    for i = watch.index, limit do
        if scene.frame and scene.frame.expired() then
            watch.index = i
            return
        end
        local id = watch.ids[i]
        if not scene.kibo_targets[id] then
            evaluate_group_record(scene, scan, id, options, i > watch.static_count)
            local entry = scan.matches[id]
            if entry and (entry.has_boss_kill or entry.has_catch) then scene.kibo_targets[id] = entry end
        end
    end
    watch.index = limit + 1
    if watch.index > #watch.ids then
        watch.index, watch.next_check = 1, clock + 2
    end
end

function U.effective_special_type(st1, st2, st3, keep_flash)
    -- If ANY source reports a catchable special (Color / FlashAndColor / Colorful / FlashAndColorful),
    -- never allow it to be downgraded to killable.
    for _, st in ipairs({st1, st2, st3}) do
        if targets.kibo_catch_specials[st] then return st, "catch" end
    end
    for _, st in ipairs({st1, st2, st3}) do
        if st == targets.kibo_flash_special then return st, targets.kibo_special_action(st, keep_flash) end
    end
    local best = (st1 and st1 > 0 and st1) or (st2 and st2 > 0 and st2) or (st3 and st3 > 0 and st3) or 0
    return best, targets.kibo_special_action(best, keep_flash)
end

function U.group_aoi_excluded(scene, unit)
    if not unit then return false end
    local g = scene.g
    local ok_gb, blocked = pcall(g.get, unit, "m_IsAOICreationBlockedByGroup")
    if ok_gb and blocked == true then return true end
    local ok_cid, cid = pcall(g.get, unit, "m_DefaultAOIContainerId")
    if not ok_cid or type(cid) ~= "number" or cid <= 0 then return false end
    local ok_aoi, aoi = pcall(g.invoke, scene.world, "get_AOI", CFG.none)
    if not ok_aoi or not aoi or g.invoke(aoi, "IsAOIPause", CFG.none) or g.get(aoi, "m_IsInLoading") then return false end
    local ok_it, item = pcall(g.invoke, aoi, "GetAOIItem", CFG.int_arg, cid)
    if not ok_it or not item then return false end
    if g.get(item, "m_ExcludeFlag") == true or g.get(item, "m_IsBlockByCond") == true then return true end
    local ok_oor, oor = pcall(g.get, item, "m_OutOfRangeReason")
    if ok_oor and (oor == CFG.aoi_oor_exclude or oor == CFG.aoi_oor_disappear) then return true end
    return false
end

local function member_eligible_by_cfg(scene, enemy_table, cfg_id, slot_st, options)
    local einfo = get_enemy_info(scene, enemy_table, cfg_id)
    if not einfo then return "loading" end
    if not einfo.is_kibo then return nil end
    local is_boss = einfo.is_boss
    local action = targets.kibo_special_action(slot_st, options.keep_flash)
    if action == "catch" then return "catch", is_boss end
    if action == "kill" and U.should_kill_info(einfo, options) then
        return "kill", is_boss
    end
    return nil
end

function M.inspect_group(scene, wmid, options, killed_slots, skip_slots, destination)
    if world.map_id(scene) ~= scene.map_id then return "map_changed" end
    local g = scene.g
    local root = g.invoke(scene.world, "get_service", CFG.none)
    local service = root and g.get(root, "map")
    if not service then return "loading", {load_stage = 0} end
    local function mark_completed(server_complete)
        if world.observe_caught_special then pcall(world.observe_caught_special, scene, wmid, nil, nil, nil) end
        if world.clear_special_marker then pcall(world.clear_special_marker, scene, wmid) end
        return "completed", server_complete and {server_complete = true} or nil
    end
    local active = g.invoke(service, "IsObjectActive", CFG.int_arg, wmid)
    local complete = g.invoke(service, "IsObjectComplete", CFG.int_arg, wmid)
    if active == false or complete == true then
        return mark_completed(complete == true)
    end
    local target = scene.kibo_targets and scene.kibo_targets[wmid]
    local affix_id = (target and target.affix_group_id) or (destination and destination.affix_group_id)
    if affix_id and U.affix_group_id(scene, service, wmid) ~= affix_id then return "completed" end
    local boss_group = (target and target.is_boss) or (destination and destination.is_boss)
    local travel_slot = destination and destination.slot
    local no_sd = not boss_group and ((target and target.no_server_data) or (destination and destination.no_server_data))
    local record = g.invoke(service, "GetServerData", CFG.int_arg, wmid)
    local sync, visible, count, unit
    local server_confirmed = false
    if record then
        local record_active = g.get(record, "active")
        local record_complete = g.get(record, "complete")
        if record_active == false or record_complete == true then
            return mark_completed(record_complete == true)
        end
        if boss_group and (complete ~= false or record_complete ~= false or g.get(record, "mapId") ~= scene.map_id) then
            return "loading", {load_stage = 1, server_confirmed = false}
        end
        sync = g.get(record, "_syncData")
        local sync_class = sync and tostring(sync)
        local valid_sync = sync ~= nil and (sync_class == "Azur.Gameplay.World.Service.Map.EnemyGroupSync"
            or sync_class == "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
            or type(sync) == "table")
        visible = valid_sync and g.invoke(sync, "get_VisibleEnemies", CFG.none) or nil
        count = visible and g.invoke(visible, "get_Count", CFG.none)
        if active ~= true or record_active ~= true then return "loading", {load_stage = 2, server_confirmed = false} end
        if not count then
            -- record._syncData 为空时，若非 Boss 且本地 WorldUnit 已加载，回退读取 unit.m_SyncData 或活体成员列表，
            -- 避免眼皮底下的活怪永久卡在 load_stage = 2。
            if not boss_group then
                unit = world.map_unit(scene, wmid)
                if unit then
                    local us, _, _, uvis, ucnt = U.read_unit_enemy_sync(g, unit)
                    if us then
                        if ucnt <= 0 then return mark_completed() end
                        sync, visible, count = us, uvis, ucnt
                        server_confirmed = true
                    end
                end
            end
            if not count and not unit then return "loading", {load_stage = 2, server_confirmed = false} end
        elseif count <= 0 then
            return mark_completed()
        else
            server_confirmed = true
        end
    elseif not no_sd then
        local live_unit = not boss_group and world.map_unit(scene, wmid) or nil
        if not live_unit then
            return "loading", {load_stage = 1, server_confirmed = false}
        end
        if active ~= true or complete ~= false then return "loading", {load_stage = 1, server_confirmed = false} end
        unit = live_unit
        local us, _, _, uvis, ucnt = U.read_unit_enemy_sync(g, unit)
        if us then
            if ucnt <= 0 then return mark_completed() end
            sync, visible, count = us, uvis, ucnt
            server_confirmed = true
        end
    else
        if active ~= true or complete ~= false then return "loading", {load_stage = 1, server_confirmed = false} end
        local ok_nc, need_create = pcall(g.invoke, service, "IsObjectNeedCreate", CFG.int_arg, wmid)
        if ok_nc and need_create == false then return "excluded" end
        unit = world.map_unit(scene, wmid)
        if not unit then
            if U.world_map_missing_or_filtered(scene, wmid, true) then return "excluded" end
            return "loading", {any_loading = true, load_stage = 3, server_confirmed = false}
        end
        local us, _, _, uvis, ucnt = U.read_unit_enemy_sync(g, unit)
        if us then
            if ucnt <= 0 then return mark_completed() end
            sync, visible, count = us, uvis, ucnt
            server_confirmed = true
        end
    end
    local wait_for_model = not destination and (boss_group or (target and server_confirmed))
    -- Track only server-visible targets still outstanding. A partial EnemyUnit list
    -- or IsAlive=false before binding the entity is not a death notification.
    local wanted = target and target.wanted_slots
    local pending, stages, visible_slots = {}, {}, {}
    if visible and count then
        for i = 0, count - 1 do
            local slot = g.invoke(visible, "get_Item", CFG.int_arg, i)
            if slot == nil then return "loading", {load_stage = 2} end
            visible_slots[slot] = true
            if (not wanted or wanted[slot])
                and not (killed_slots and killed_slots[slot]) and not (skip_slots and skip_slots[slot]) then
                pending[slot] = true
            end
        end
    elseif wanted then
        for slot in pairs(wanted) do
            visible_slots[slot] = true
            if not (killed_slots and killed_slots[slot]) and not (skip_slots and skip_slots[slot]) then
                pending[slot] = true
            end
        end
    elseif unit then
        -- 本地已加载但无 _syncData 且尚未加入 kibo_targets（如 find_loaded_nearby_group 发现的近身组）：
        -- 从 m_EnemyUnitList 读取存活槽位，避免 pending 为空误判为 completed。
        local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
        local mlist = ok_grp and grp and g.get(grp, "m_EnemyUnitList")
        local mcnt = mlist and g.invoke(mlist, "get_Count", CFG.none) or 0
        for i = 0, mcnt - 1 do
            local mem = g.invoke(mlist, "get_Item", CFG.int_arg, i)
            if mem then
                local slot = g.invoke(mem, "get_ObjIndex", CFG.none)
                local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", CFG.none)
                local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
                if slot ~= nil and not (ok_ds and dead_sync == true) and not (ok_rm and removing == true) then
                    visible_slots[slot] = true
                    if not (killed_slots and killed_slots[slot]) and not (skip_slots and skip_slots[slot]) then
                        pending[slot] = true
                    end
                end
            end
        end
    end
    -- Reconcile the previous catch even if only other slots remain.
    local caught = world.observe_caught_special and world.observe_caught_special(scene, wmid, record, sync, visible)
    -- Other visible slots can belong to filtered or already handled siblings.
    -- No local model is needed to finish the selected slots in that case.
    if not next(pending) then return "completed", {visible_slots = visible_slots} end
    if travel_slot ~= nil and not pending[travel_slot] then return "retarget" end
    local function remove_caught_slots()
        if not world.caught_special_hidden then return end
        for slot in pairs(pending) do
            if world.caught_special_hidden(scene, wmid, slot) then pending[slot] = nil end
        end
    end
    local function loading(stage)
        if caught and stage < 6 then
            remove_caught_slots()
            if not next(pending) then return "completed", {visible_slots = visible_slots} end
            if travel_slot ~= nil and not pending[travel_slot] then return "retarget" end
        end
        return "loading", {server_confirmed = server_confirmed, any_loading = true, loading_slots = pending,
            load_stage = stage, slot_stages = stages, visible_slots = visible_slots}
    end

    unit = unit or world.map_unit(scene, wmid)
    if not unit then
        if not wait_for_model and U.world_map_missing_or_filtered(scene, wmid, no_sd and not record) then return "excluded" end
        return loading(3)
    end
    if U.group_aoi_excluded(scene, unit) then
        if wait_for_model then return loading(4) end
        return "excluded"
    end
    local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
    local mlist = ok_grp and grp and g.get(grp, "m_EnemyUnitList")
    local mcnt = mlist and g.invoke(mlist, "get_Count", CFG.none) or 0
    if mcnt <= 0 then return loading(mlist and 5 or 4) end

    local enemy_table = find_class(scene, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable")
    local sync_st = sync and g.invoke(sync, "get_SpecialType", CFG.none) or 0
    local sync_si = sync and g.invoke(sync, "get_SpecialIndex", CFG.none) or -1

    local origin = world.player(scene)
    local catch_members, kill_members, unloaded_members, kept_specials = {}, {}, {}, nil
    for i = 0, mcnt - 1 do
        local mem = g.invoke(mlist, "get_Item", CFG.int_arg, i)
        if mem then
            local slot = g.invoke(mem, "get_ObjIndex", CFG.none)
            local expected = pending[slot]
            local already_handled = slot == nil or (wanted and not visible_slots[slot]) or (boss_group and not expected)
                or (killed_slots and killed_slots[slot]) or (skip_slots and skip_slots[slot])
            local alive = g.invoke(mem, "IsAlive", CFG.none) == true
            local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", CFG.none)
            local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
            -- An old local unit can be tearing down while its replacement streams in.
            -- Only a synced death can settle a confirmed visible slot during removal.
            local replacing = (boss_group or (target and server_confirmed)) and expected and ok_rm and removing == true and not (ok_ds and dead_sync == true)
            if slot ~= nil and not (replacing and wait_for_model) then pending[slot] = nil end
            if slot == travel_slot and slot ~= nil and (replacing or (ok_ds and dead_sync == true)) then
                return "retarget"
            end
            if not already_handled and (alive or expected) and not (ok_ds and dead_sync == true) and not (ok_rm and removing == true) then
                stages[slot] = 1
                local ment, mhandle = U.resolve_monster(g, mem)
                if not alive or not ment or not mhandle then
                    local aoi_st, aoi_item = U.member_aoi_state(scene, mem)
                    if aoi_st == "excluded" then
                        if wait_for_model and expected then pending[slot] = true end
                    else
                        local ok_c, cfg_id = pcall(g.invoke, mem, "GetConfigId", CFG.none)
                        if not ok_c or type(cfg_id) ~= "number" or cfg_id <= 0 then
                            -- Brand-new EnemyUnit may report configId == 0 before init completes.
                            pending[slot] = true
                        else
                            stages[slot] = 2
                            local ok_s1, st1 = pcall(g.invoke, mem, "get_SpecialTypeParam", CFG.none)
                            local st3 = (sync_st >= 1 and sync_st <= 5 and slot == sync_si) and sync_st or 0
                            local eff_st = U.effective_special_type(ok_s1 and st1 or 0, 0, st3, options.keep_flash)
                            local elig_act, is_boss = member_eligible_by_cfg(scene, enemy_table, cfg_id, eff_st, options)
                            if elig_act == "loading" then
                                pending[slot] = expected
                            elseif elig_act then
                                if aoi_st == "out_of_range" then
                                    local pos
                                    if aoi_item then
                                        local ok_cp, cpos = pcall(g.get, aoi_item, "m_CachePosition")
                                        if ok_cp then pos = U.valid_pos(g, cpos) end
                                    end
                                    if not pos then
                                        local ok_p, mpos = pcall(g.invoke, mem, "GetPosition", CFG.none)
                                        if ok_p then pos = U.valid_pos(g, mpos) end
                                    end
                                    -- AOI range flags lag behind the player's arrival. Moving again
                                    -- to the same spawn can restart streaming on every poll.
                                    if pos and is_boss and origin and U.in_kill_range(g, origin,
                                        g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"), M.boss_approach_range) then
                                        pending[slot] = true
                                    elseif pos then
                                        unloaded_members[#unloaded_members + 1] = {
                                            slot = slot, is_boss = is_boss, special_type = eff_st,
                                            has_catch = elig_act == "catch",
                                            x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")
                                        }
                                    else
                                        pending[slot] = true
                                    end
                                else
                                    pending[slot] = true
                                end
                            end
                        end
                    end
                else
                    local mdata = g.get(ment, "data")
                    local ap = mdata and g.invoke(mdata, "get_aliveProperty", CFG.none)
                    local hp = ap and g.invoke(ap, "get_TotalHp", CFG.none) or 0
                    local max_hp = ap and g.invoke(ap, "get_totalMaxHp", CFG.none) or 0
                    stages[slot] = ap and 4 or 3
                    if max_hp <= 0 or hp <= 0 then
                        -- A visible slot can bind before its HP snapshot arrives.
                        if expected or max_hp <= 0 then pending[slot] = true end
                    else
                        stages[slot] = 5
                        local cfg_id = g.invoke(mdata, "get_configId", CFG.none)
                        local entity_id = g.invoke(mdata, "get_entityId", CFG.none)
                        local einfo = get_enemy_info(scene, enemy_table, cfg_id)
                        if not cfg_id or cfg_id <= 0 or not entity_id or entity_id == 0 or (expected and not einfo) then
                            pending[slot] = true
                        elseif einfo and einfo.is_kibo then
                            local ok_s1, st1 = pcall(g.invoke, mem, "get_SpecialTypeParam", CFG.none)
                            local ok_s2, st2 = pcall(g.invoke, mdata, "get_SpecialTypeParam", CFG.none)
                            local st3 = (sync_st >= 1 and sync_st <= 5 and slot == sync_si) and sync_st or 0
                            local eff_st, action = U.effective_special_type(
                                ok_s1 and st1 or 0, ok_s2 and st2 or 0, st3, options.keep_flash)
                            -- A spawn slot is not a reliable distance check for a moving catch target.
                            local pos = U.monster_position(g, mdata, action ~= "catch" and mem)
                            local is_boss = einfo.is_boss
                            local entry = {
                                mem = mem, ment = ment, handle = mhandle, data = mdata, ap = ap,
                                entity_id = entity_id, is_kibo = true, wmid = wmid,
                                uuid = g.get(mdata, "UUID"),
                                cfg_id = cfg_id, pet_id = einfo.pet_id, slot = slot,
                                name = einfo.name or "奇波",
                                hp = hp, max_hp = max_hp > 0 and max_hp or hp,
                                is_boss = is_boss, catch_ratio = einfo.catch_ratio,
                                special_type = eff_st,
                                x = pos and g.get(pos, "x") or 0,
                                y = pos and g.get(pos, "y") or 0,
                                z = pos and g.get(pos, "z") or 0
                            }
                            if action == "catch" and not pos then
                                pending[slot] = true
                            elseif action == "catch" then
                                catch_members[#catch_members + 1] = entry
                            elseif action == "keep" then
                                kept_specials = kept_specials or {}
                                kept_specials[#kept_specials + 1] = entry
                            elseif action == "kill" and U.should_kill_info(einfo, options) then
                                if not pos or not origin then
                                    pending[slot] = true
                                elseif U.in_kill_range(g, origin, entry.x, entry.y, entry.z) then
                                    kill_members[#kill_members + 1] = entry
                                else
                                    -- Already loaded but outside reach. Approach like a distant sibling.
                                    unloaded_members[#unloaded_members + 1] = entry
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if world.note_special_seen then
        for i = #catch_members, 1, -1 do
            local m = catch_members[i]
            pcall(world.note_special_seen, scene, wmid, m.slot, m.x, m.y, m.z, m.entity_id)
            -- note_special_seen releases the hold for a new entity in the same slot.
            if world.caught_special_hidden and world.caught_special_hidden(scene, wmid, m.slot) then
                table.remove(catch_members, i)
            end
        end
        if kept_specials then
            for _, m in ipairs(kept_specials) do
                pcall(world.note_special_seen, scene, wmid, m.slot, m.x, m.y, m.z, m.entity_id)
            end
        end
    end

    if caught then
        remove_caught_slots()
        if world.caught_special_hidden then
            for i = #unloaded_members, 1, -1 do
                local m = unloaded_members[i]
                if m.has_catch and world.caught_special_hidden(scene, wmid, m.slot) then
                    table.remove(unloaded_members, i)
                end
            end
        end
    end
    if travel_slot ~= nil and world.caught_special_hidden and world.caught_special_hidden(scene, wmid, travel_slot) then
        return "retarget"
    end
    if #catch_members == 0 and #kill_members == 0 and #unloaded_members == 0 then
        if next(pending) then return loading(6) end
        return "completed", {visible_slots = visible_slots}
    end
    if not server_confirmed then
        for _, list in ipairs({unloaded_members, catch_members, kill_members}) do
            for _, m in ipairs(list) do
                if m.entity_id and (travel_slot == nil or m.slot == travel_slot) then
                    server_confirmed = true
                    break
                end
            end
            if server_confirmed then break end
        end
    end
    return "ready", {
        server_confirmed = server_confirmed,
        visible_slots = visible_slots,
        catch_members = catch_members,
        kill_members = kill_members,
        unloaded_members = unloaded_members,
        kept_specials = kept_specials,
        any_loading = next(pending) ~= nil,
        loading_slots = pending, load_stage = 6, slot_stages = stages
    }
end

local function now_sec(scene)
    local time_cls = find_class(scene, "kibo_time_cls", "UnityEngine", "Time")
    if not time_cls then return nil end
    local ok, t = pcall(scene.g.invoke, time_cls, "get_realtimeSinceStartup", CFG.none)
    return ok and type(t) == "number" and t or nil
end

M.combat_time = now_sec

-- A late combat pass gets only what is left of the mod's update, including
-- direct catch attempts that do not go through combat_batch.
function U.deadline_for(scene, start, duration, batch)
    local deadline = scene.frame and scene.frame.deadline
    if batch then deadline = math.min(deadline or batch, batch) end
    if start then deadline = math.min(deadline or math.huge, start + duration) end
    return deadline
end

local function deadline_reached(scene, deadline)
    if scene.frame and scene.frame.spent then return true end
    if not deadline then return false end
    local now = now_sec(scene)
    return not now or now >= deadline
end

-- Visit each target at most once per update. Resume at the first unserved
-- entity even when dead targets disappear or the distance order changes.
function M.combat_batch(scene, owner, list, step, started)
    local count = #list
    if count == 0 then return end
    local first = 1
    if owner.next_attack then
        for i, item in ipairs(list) do
            if (item.member or item).entity_id == owner.next_attack then first = i; break end
        end
    end
    owner.next_attack = nil
    local start = started or M.combat_time(scene)
    local deadline = U.deadline_for(scene, start, CFG.burst_time_budget)
    local limit = start and 12 or 4
    local hits = math.floor(M.kill_burst_hits / math.min(count, limit))
    for n = 0, count - 1 do
        local item = list[(first - 1 + n) % count + 1]
        local spent = scene.frame and scene.frame.spent
        local now = not spent and deadline and M.combat_time(scene)
        if n >= limit or spent or (deadline and (not now or now >= deadline)) then
            owner.next_attack = (item.member or item).entity_id
            return
        end
        local until_time = deadline
        if now and count > 1 then
            until_time = math.min(deadline, now + math.max(0.006, (deadline - now) / (count - n)))
        end
        if step(item, hits, until_time) == false then return end
    end
    -- When the floating-text queue is full, a visit may send no hits.
    -- Rotate priority so the same Boss cannot consume all new slots.
    if count > 1 then
        local next_item = list[first % count + 1]
        owner.next_attack = (next_item.member or next_item).entity_id
    end
end

local function collect_live_nearby_groups(scene, px, py, pz, limit_sq, ignore_ids, seen_ids, candidates, defense_field, sweep)
    local g = scene.g
    local wm_cls = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    if not wm_cls then return end
    local ok_wm, wm = pcall(g.invoke, wm_cls, "get_Instance", CFG.none)
    if not ok_wm or not wm then return end
    local ok_em, em = pcall(g.get, wm, "m_entityManager")
    if not ok_em or not em then return end
    local ok_ml, mlist = pcall(g.get, em, defense_field or "m_monsterList")
    if not ok_ml or not mlist then return end
    local ok_mc, mcnt = pcall(g.invoke, mlist, "get_Count", CFG.none)
    if not ok_mc or type(mcnt) ~= "number" or mcnt <= 0 then return end

    local worldmap_table = find_class(scene, "worldmap_table", "Azur.Gameplay.Table", "TDWorldmapTable")
    local limit, start = math.min(mcnt, CFG.nearby_handle_cap), 0
    if sweep then
        start = sweep.offset or 0
        if start >= mcnt then return end
        limit = math.min(mcnt - start, sweep.remaining)
        sweep.remaining = sweep.remaining - limit
    elseif defense_field then
        limit = math.min(mcnt, 24)
        scene.kibo_defense_cursor = scene.kibo_defense_cursor or {}
        start = scene.kibo_defense_cursor[defense_field] or 0
        scene.kibo_defense_cursor[defense_field] = (start + limit) % mcnt
    end
    for i = 0, limit - 1 do
        if i % 4 == 0 and scene.frame and scene.frame.expired() then
            if sweep then return start + i end
            if defense_field then scene.kibo_defense_cursor[defense_field] = (start + i) % mcnt end
            return
        end
        local ok_h, h = pcall(g.invoke, mlist, "get_Item", CFG.int_arg, (start + i) % mcnt)
        if ok_h and h then
            local ment
            local ok_iv, is_valid = pcall(g.invoke, h, "IsValid", CFG.none)
            if ok_iv then
                if is_valid == true then
                    local ok_ge, ent = pcall(g.invoke, h, "get_entity", CFG.none)
                    if ok_ge then ment = ent end
                end
            else
                ment = h
            end
            local ok_md, mdata
            if ment then ok_md, mdata = pcall(g.get, ment, "data") end
            if ok_md and mdata then
                local ok_bu, bu = pcall(g.invoke, mdata, "get_BelongUnit", CFG.none)
                bu = ok_bu and bu or nil
                -- 无论 m_monsterList 还是 m_kiBoEntityList，均优先读取 mdata:get_worldMapId()，
                -- 再回退 BelongUnit / BelongGroup 的 get_ObjID()，避免 m_monsterList 缺少 BelongUnit 或 ObjID 不匹配而漏怪。
                local ok_oid, wmid = pcall(g.invoke, mdata, "get_worldMapId", CFG.none)
                if bu and not (ok_oid and type(wmid) == "number" and wmid > 0) then
                    ok_oid, wmid = pcall(g.invoke, bu, "get_ObjID", CFG.none)
                end
                if bu and not (ok_oid and type(wmid) == "number" and wmid > 0) then
                    local ok_bg, bg = pcall(g.invoke, bu, "get_BelongGroup", CFG.none)
                    if ok_bg and bg then
                        ok_oid, wmid = pcall(g.invoke, bg, "get_ObjID", CFG.none)
                    end
                end
                if ok_oid and type(wmid) == "number" and wmid > 0
                    and not seen_ids[wmid]
                    and not (ignore_ids and ignore_ids[wmid])
                    and not U.is_mythical_group(scene.map_id, wmid, nil) then
                    local pos = U.monster_position(g, mdata, bu)
                    if pos then
                        local mx, my, mz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
                        local dx, dy, dz = mx - px, my - py, mz - pz
                        local d2 = dx * dx + dy * dy + dz * dz
                        if d2 <= limit_sq then
                            local row_info = get_worldmap_row(scene, worldmap_table, wmid)
                            local spawner_id = row_info and row_info.spawner_id
                            -- 50m 内已经实体刷出的活体奇波必然在可玩区域，不再因静态表 area_id 误拦。
                            if not U.is_mythical_group(scene.map_id, wmid, spawner_id) then
                                seen_ids[wmid] = true
                                candidates[#candidates + 1] = {
                                    entry = {
                                        id = wmid, kind = "kibo",
                                        x = mx, y = my, z = mz,
                                        has_catch = false, has_kill = false, is_boss = false
                                    },
                                    d2 = d2,
                                    from_live = true
                                }
                            end
                        end
                    end
                end
            end
        end
    end
    if sweep and start + limit < mcnt then return start + limit end
end

CFG.live_lists = {"m_monsterList", "m_kiBoEntityList"}

function M.find_loaded_nearby_group(scene, options, has_purple, ignore_ids, max_range)
    local targets_map = scene.kibo_targets
    if not targets_map then return nil end
    local ppos = world.player(scene)
    if not ppos then return nil end
    local g = scene.g
    local px, py, pz = g.get(ppos, "x"), g.get(ppos, "y"), g.get(ppos, "z")
    local limit_sq = (max_range or M.kill_range)^2

    local sweep = options and options.pet_ids and (scene.kibo_nearby or {source = 1, seen = {}}) or nil
    scene.kibo_nearby = nil
    local candidates, seen_ids
    if sweep and sweep.candidates then
        candidates, seen_ids = sweep.candidates, sweep.seen
    else
        candidates, seen_ids = {}, sweep and sweep.seen or {}
        for id, entry in pairs(targets_map) do
            if not seen_ids[id] and not (ignore_ids and ignore_ids[id]) then
                local dx, dy, dz = entry.x - px, entry.y - py, entry.z - pz
                local d2 = dx * dx + dy * dy + dz * dz
                if d2 <= limit_sq then
                    seen_ids[id] = true
                    candidates[#candidates + 1] = {entry = entry, d2 = d2}
                end
            end
        end
        if sweep then
            sweep.remaining = CFG.nearby_handle_cap
            while CFG.live_lists[sweep.source] do
                sweep.offset = collect_live_nearby_groups(scene, px, py, pz, limit_sq, ignore_ids,
                    seen_ids, candidates, CFG.live_lists[sweep.source], sweep)
                if sweep.offset then break end
                sweep.source = sweep.source + 1
            end
        else
            collect_live_nearby_groups(scene, px, py, pz, limit_sq, ignore_ids, seen_ids, candidates)
            collect_live_nearby_groups(scene, px, py, pz, limit_sq, ignore_ids, seen_ids, candidates, "m_kiBoEntityList")
        end
        table.sort(candidates, function(a, b) return a.d2 < b.d2 end)
    end
    if #candidates == 0 and not (sweep and sweep.offset) then return nil end

    local catch_allowed
    local function can_catch()
        if catch_allowed == nil then
            if type(has_purple) == "function" then
                catch_allowed = has_purple() == true
            else
                catch_allowed = has_purple == true
            end
        end
        return catch_allowed
    end

    local t0 = now_sec(scene)
    local deadline = U.deadline_for(scene, t0, CFG.nearby_inspect_budget)
    local best_entry, best_info, best_catch
    local checked = 0
    local index = sweep and sweep.index or 1
    while index <= #candidates do
        if checked > 0 and (checked >= CFG.nearby_inspect_cap or deadline_reached(scene, deadline)) then break end
        local cand = candidates[index]
        index = index + 1
        local entry = cand.entry
        if not (ignore_ids and ignore_ids[entry.id]) and world.map_unit(scene, entry.id) then
            checked = checked + 1
            local gstatus, info = M.inspect_group(scene, entry.id, options)
            if gstatus == "map_changed" then return nil end
            if gstatus == "completed" or gstatus == "excluded" then
                targets_map[entry.id] = nil
            elseif gstatus == "ready" and info then
                local boss
                for _, m in ipairs(info.kill_members) do
                    if m.is_boss then boss = m; break end
                end
                if cand.from_live then
                    entry.has_catch = #info.catch_members > 0
                    entry.has_kill = #info.kill_members > 0
                    entry.has_boss_kill = boss ~= nil
                    entry.is_boss = entry.has_boss_kill
                    for _, m in ipairs(info.catch_members) do
                        if m.is_boss then entry.is_boss = true end
                    end
                    if entry.has_catch or entry.has_kill then
                        targets_map[entry.id] = entry
                    end
                end
                -- Live groups may have appeared since the last map scan.
                if options.kill_boss and boss then
                    entry.is_boss, entry.has_boss_kill, entry.has_kill = true, true, true
                    entry.x, entry.y, entry.z = boss.x, boss.y, boss.z
                    return entry, info
                end
                local catch = not best_catch and #info.catch_members > 0 and can_catch()
                if catch or (#info.kill_members > 0 and not best_entry) then
                    local m = catch and info.catch_members[1] or info.kill_members[1]
                    if m.x ~= 0 or m.y ~= 0 or m.z ~= 0 then entry.x, entry.y, entry.z = m.x, m.y, m.z end
                    best_entry, best_info, best_catch = entry, info, catch
                    if catch and not options.kill_boss then return entry, info end
                end
            end
        end
    end
    if sweep and not best_entry and (index <= #candidates or sweep.offset) then
        sweep.candidates, sweep.index = nil, nil
        if index <= #candidates then sweep.candidates, sweep.index = candidates, index end
        scene.kibo_nearby = sweep
    end
    return best_entry, best_info
end

function M.diagnose_nearby_skipped(scene, options, max_range)
    local ppos = world.player(scene)
    if not ppos then return nil end
    local g = scene.g
    local wm_cls = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    if not wm_cls then return nil end
    local ok_wm, wm = pcall(g.invoke, wm_cls, "get_Instance", CFG.none)
    if not ok_wm or not wm then return nil end
    local ok_em, em = pcall(g.get, wm, "m_entityManager")
    if not ok_em or not em then return nil end
    local enemy_table = find_class(scene, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable")
    local ok_rt, root = pcall(g.invoke, scene.world, "get_service", CFG.none)
    local service = ok_rt and root and g.get(root, "map") or nil
    local px, py, pz = g.get(ppos, "x"), g.get(ppos, "y"), g.get(ppos, "z")
    if type(px) ~= "number" or type(py) ~= "number" or type(pz) ~= "number" then return nil end
    local limit_sq = (max_range or M.kill_range) ^ 2
    local seen_eid, samples = {}, {}
    for _, field in ipairs({"m_monsterList", "m_kiBoEntityList"}) do
        local ok_ml, mlist = pcall(g.get, em, field)
        local ok_mc, mcnt = false, 0
        if ok_ml and mlist then ok_mc, mcnt = pcall(g.invoke, mlist, "get_Count", CFG.none) end
        if ok_mc and type(mcnt) == "number" and mcnt > 0 then
            for i = 0, math.min(mcnt, 32) - 1 do
                if #samples >= 4 then break end
                local ok_h, h = pcall(g.invoke, mlist, "get_Item", CFG.int_arg, i)
                local ment = nil
                if ok_h and h then
                    local ok_iv, is_valid = pcall(g.invoke, h, "IsValid", CFG.none)
                    if ok_iv then
                        if is_valid == true then
                            local ok_ge, ent = pcall(g.invoke, h, "get_entity", CFG.none)
                            if ok_ge then ment = ent end
                        end
                    else
                        ment = h
                    end
                end
                local ok_md, mdata = false, nil
                if ment then ok_md, mdata = pcall(g.get, ment, "data") end
                if ok_md and mdata then
                    local ok_camp, camp = pcall(g.invoke, mdata, "get_campType", CFG.none)
                    local hostile = (not ok_camp) or camp == CFG.camp_monster or camp == CFG.camp_monster2
                    local ok_eid, eid = pcall(g.invoke, mdata, "get_entityId", CFG.none)
                    if hostile and ok_eid and type(eid) == "number" and eid > 0 and not seen_eid[eid] then
                        seen_eid[eid] = true
                        local ok_ap, ap = pcall(g.invoke, mdata, "get_aliveProperty", CFG.none)
                        local ok_hp, hp = false, nil
                        if ok_ap and ap then ok_hp, hp = pcall(g.invoke, ap, "get_TotalHp", CFG.none) end
                        local pos = U.monster_position(g, mdata, nil)
                        if ok_hp and type(hp) == "number" and hp > 0 and pos then
                            local dx = g.get(pos, "x") - px
                            local dy = g.get(pos, "y") - py
                            local dz = g.get(pos, "z") - pz
                            if dx * dx + dy * dy + dz * dz <= limit_sq then
                                local ok_cfg, cfg_id = pcall(g.invoke, mdata, "get_configId", CFG.none)
                                cfg_id = ok_cfg and type(cfg_id) == "number" and cfg_id or nil
                                local einfo = cfg_id and get_enemy_info(scene, enemy_table, cfg_id)
                                local ok_st, st_val = pcall(g.invoke, mdata, "get_SpecialTypeParam", CFG.none)
                                st_val = (ok_st and type(st_val) == "number") and st_val or 0
                                local name = (einfo and einfo.name) or ("id:" .. tostring(cfg_id or 0))
                                local reason = "other"
                                if not einfo or not einfo.is_kibo then
                                    reason = "non_kibo"
                                else
                                    local act = targets.kibo_special_action(st_val, options and options.keep_flash)
                                    if act == "keep" then
                                        reason = "keep_flash"
                                    elseif act == "kill" and options and not U.should_kill_info(einfo, options) then
                                        reason = "filter"
                                    else
                                        local ok_wm2, wmid = pcall(g.invoke, mdata, "get_worldMapId", CFG.none)
                                        wmid = (ok_wm2 and type(wmid) == "number" and wmid > 0) and wmid or nil
                                        if not wmid then
                                            local ok_bu, bu = pcall(g.invoke, mdata, "get_BelongUnit", CFG.none)
                                            if ok_bu and bu then
                                                local ok_oid, oid = pcall(g.invoke, bu, "get_ObjID", CFG.none)
                                                if ok_oid and type(oid) == "number" and oid > 0 then wmid = oid end
                                            end
                                        end
                                        if wmid and service then
                                            local ok_a, actv = pcall(g.invoke, service, "IsObjectActive", CFG.int_arg, wmid)
                                            local ok_c, comp = pcall(g.invoke, service, "IsObjectComplete", CFG.int_arg, wmid)
                                            local ok_r, rec = pcall(g.invoke, service, "GetServerData", CFG.int_arg, wmid)
                                            if (ok_a and actv ~= true) or (ok_c and comp ~= false) then
                                                reason = "inactive"
                                            elseif U.world_map_missing_or_filtered(scene, wmid, true) then
                                                reason = "filtered"
                                            elseif not (ok_r and rec) then
                                                reason = "no_sd:" .. tostring(wmid)
                                            elseif U.world_map_missing_or_filtered(scene, wmid, false) then
                                                reason = "missing:" .. tostring(wmid)
                                            else
                                                local wm_tbl = find_class(scene, "worldmap_table", "Azur.Gameplay.Table", "TDWorldmapTable")
                                                local rinfo = wm_tbl and get_worldmap_row(scene, wm_tbl, wmid) or nil
                                                local ra = g.get(rec, "active")
                                                local rc = g.get(rec, "complete")
                                                local rmap = g.get(rec, "mapId")
                                                local rsy = g.get(rec, "_syncData")
                                                local rvis = -1
                                                if rsy then
                                                    local ok_v, vl = pcall(g.invoke, rsy, "get_VisibleEnemies", CFG.none)
                                                    if ok_v and vl then rvis = g.invoke(vl, "get_Count", CFG.none) or -1 end
                                                end
                                                local u = world.map_unit(scene, wmid)
                                                local ub = false
                                                if u then
                                                    local ok_b, blk = pcall(g.get, u, "m_IsAOICreationBlockedByGroup")
                                                    ub = ok_b and blk == true
                                                end
                                                local ok_ig, ig_st, ig_inf = pcall(M.inspect_group, scene, wmid, options)
                                                local ig_s = ok_ig and (tostring(ig_st) .. (ig_inf and ig_inf.load_stage and (":" .. tostring(ig_inf.load_stage)) or "")) or "err"
                                                local in_ids = (scene.kibo_scan_id_set and scene.kibo_scan_id_set[wmid]) and "Y" or "N"
                                                reason = string.format("wmid=%d[in=%s,m=%s,ra=%s,rc=%s,sy=%s,vis=%d,sp=%s,ar=%s,ex=%s,u=%s%s,ig=%s]",
                                                    wmid, in_ids, tostring(rmap), ra and "T" or "F", rc and "T" or "F",
                                                    rsy and (tostring(rsy):match("([^%.]+)$") or "?") or "nil", rvis,
                                                    tostring(rinfo and rinfo.spawner_id or "nil"),
                                                    tostring(rinfo and rinfo.area_id or "nil"),
                                                    tostring(rinfo and rinfo.expand_id or "nil"),
                                                    u and "Y" or "N", ub and "/blk" or "", ig_s)
                                            end
                                        else
                                            reason = "no_wmid"
                                        end
                                    end
                                end
                                samples[#samples + 1] = string.format("%s(%s)", name, reason)
                            end
                        end
                    end
                end
            end
        end
    end
    if #samples > 0 then
        return table.concat(samples, ", ")
    end
    return nil
end

function U.is_non_hostile_camp(camp)
    return camp == CFG.camp_player or camp == CFG.camp_neutral or camp == CFG.camp_other_player
end

function U.is_hostile_camp(camp)
    return camp == CFG.camp_monster or camp == CFG.camp_monster2
end

-- Avoid copying the world registry or re-reading the current group when
-- inspect_group already supplied its members for an ordinary kill batch.
local function nearby_units(scene, group_id, px, py, pz, limit_sq, include_current)
    local candidates, seen = {}, {[group_id] = true}
    if include_current then candidates[1] = {entry = {id = group_id}, d2 = 0} end
    for _, field in ipairs({"m_monsterList", "m_kiBoEntityList"}) do
        collect_live_nearby_groups(scene, px, py, pz, limit_sq, nil, seen, candidates, field)
    end
    table.sort(candidates, function(a, b) return a.d2 < b.d2 end)
    local units = {}
    for i = 1, math.min(#candidates, CFG.nearby_inspect_cap) do
        local id = candidates[i].entry.id
        units[#units + 1] = world.map_unit(scene, id)
    end
    return units
end

-- The live group can receive a respawned variant before the map service does.
function U.live_special_slots(g, unit, group)
    local slots = {}
    local ok, sync = pcall(g.get, unit, "m_SyncData")
    if ok and sync then
        local ok_st, st = pcall(g.invoke, sync, "get_SpecialType", CFG.none)
        local ok_si, si = pcall(g.invoke, sync, "get_SpecialIndex", CFG.none)
        if ok_st and targets.kibo_special_labels[st] and ok_si and si ~= nil then slots[si] = true end
    end
    if group then
        local ok_st, st = pcall(g.get, group, "m_SpecialTypeParam")
        local ok_si, si = pcall(g.get, group, "m_SpecialIndex")
        if ok_st and targets.kibo_special_labels[st] and ok_si and si ~= nil then slots[si] = true end
    end
    return slots
end

-- TotalHp includes unacknowledged damage. In a dungeon an entire batch
-- can remain in the index map even while the enemy is still fighting.
-- Only consider a live, bound world slot. EntityManager also lists corpses.
function U.pending_damage_hp(g, mem, ment, ap, eid, total)
    if not mem or g.get(mem, "m_IsInBattle") ~= true
        or g.invoke(mem, "get_EntityID", CFG.none) ~= eid
        or g.invoke(mem, "IsDeadBySyncData", CFG.none) ~= false
        or g.invoke(ment, "get_isAlive", CFG.none) ~= true then return end
    local hp = g.invoke(ap, "get_hp", CFG.none)
    local delta = g.get(ap, "m_totalDamageIndexValue")
    if type(hp) == "number" and hp > 0 and type(delta) == "number" and delta < 0
        and math.abs(hp + delta - total) < 0.5 then return hp end
end

function M.find_loaded_kibos_in_range(scene, max_range, current_group_id, options, resume, include_current, hotkey)
    local ppos = world.player(scene)
    if not ppos then return {} end
    local g = scene.g
    local px, py, pz = g.get(ppos, "x"), g.get(ppos, "y"), g.get(ppos, "z")
    local limit_sq = (max_range or M.kill_range)^2

    local enemy_table = find_class(scene, "kibo_enemy_table", "Azur.Gameplay.Table", "TDEnemyTable")
    local ok_svc, svc = pcall(g.invoke, scene.world, "get_service", CFG.none)
    local service = ok_svc and svc and g.get(svc, "map") or nil
    local results, seen = {}, {}
    local stats = {world_units = 0, entity_monsters = 0, rejects = {}, samples = {}}

    local function reject(reason, entity_id, cfg_id, camp, hp)
        stats.rejects[reason] = (stats.rejects[reason] or 0) + 1
        if #stats.samples < 4 and reason ~= "seen" then
            stats.samples[#stats.samples + 1] = ("%s:eid=%s,cfg=%s,camp=%s,hp=%s"):format(
                reason, tostring(entity_id), tostring(cfg_id), tostring(camp), tostring(hp))
        end
    end

    local function try_add_monster(wmid, spawner_id, mem, ment, mhandle, mdata, sync_st, sync_si, strict_camp, protected_slots)
        if not ment or not mdata then return end
        local ok_eid, entity_id = pcall(g.invoke, mdata, "get_entityId", CFG.none)
        entity_id = ok_eid and entity_id or nil
        if resume and entity_id ~= resume.entity_id and (not wmid or wmid ~= resume.wmid) then return end
        local ok_camp, camp = pcall(g.invoke, mdata, "get_campType", CFG.none)
        local ok_dis, disappearing = pcall(g.get, ment, "m_IsDisappearing")
        if ok_dis and disappearing == true then return reject("disappearing", entity_id, nil, camp) end
        local ok_wd, wait_del = pcall(g.invoke, mdata, "get_isWaitDelete", CFG.none)
        if ok_wd and wait_del == true then return reject("wait_delete", entity_id, nil, camp) end

        if strict_camp then
            if not (ok_camp and U.is_hostile_camp(camp)) then return reject("camp", entity_id, nil, camp) end
        elseif ok_camp and U.is_non_hostile_camp(camp) then
            return reject("camp", entity_id, nil, camp)
        end

        if not entity_id or entity_id == 0 then return reject("no_eid", nil, nil, camp) end
        if seen[entity_id] then return reject("seen", entity_id) end

        -- EntityManager can already contain a later wave. Defer it only
        -- when the slot identifies a different live enemy in this scan.
        if strict_camp and not current_group_id and mem then
            local bound, id = pcall(g.invoke, mem, "get_EntityID", CFG.none)
            if bound and id ~= entity_id and seen[id] then
                return reject("occupied_slot", entity_id, nil, camp)
            end
        end

        -- The old health component can disappear between a BREAK and the next scan.
        local ok_ap, ap = pcall(g.invoke, mdata, "get_aliveProperty", CFG.none)
        if not ok_ap or not ap then return reject("hp", entity_id, nil, camp) end
        local ok_hp, hp = pcall(g.invoke, ap, "get_TotalHp", CFG.none)
        if not ok_hp or type(hp) ~= "number" then return reject("hp", entity_id, nil, camp) end
        local pending_total
        if hp <= 0 then
            if hotkey and not strict_camp and U.is_hostile_camp(camp) then
                local ok, actual = pcall(U.pending_damage_hp, g, mem, ment, ap, entity_id, hp)
                if ok and actual then pending_total, hp = hp, actual end
            end
            if not pending_total then return reject("hp", entity_id, nil, camp, hp) end
        end
        local ok_max, max_hp = pcall(g.invoke, ap, "get_totalMaxHp", CFG.none)
        if resume and (not ok_max or type(max_hp) ~= "number" or max_hp < hp) then
            return reject("max_hp", entity_id, nil, camp, hp)
        end

        local pos = U.monster_position(g, mdata, mem)
        if not pos then return reject("no_pos", entity_id, nil, camp, hp) end

        local mx, my, mz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
        local dx, dy, dz = mx - px, my - py, mz - pz
        local d2 = dx * dx + dy * dy + dz * dz
        if d2 > limit_sq then return reject("range", entity_id, nil, camp, hp) end

        local ok_cfg, cfg_id = pcall(g.invoke, mdata, "get_configId", CFG.none)
        cfg_id = ok_cfg and cfg_id or nil
        local einfo = cfg_id and get_enemy_info(scene, enemy_table, cfg_id) or nil
        if pending_total and (not einfo or not einfo.is_kibo or einfo.is_boss
            or not ok_max or type(max_hp) ~= "number" or hp > max_hp) then
            return reject("hp", entity_id, cfg_id, camp, pending_total)
        end
        if not einfo and not (ok_camp and U.is_hostile_camp(camp)) then return reject("no_info", entity_id, cfg_id, camp, hp) end

        local is_kibo = einfo and einfo.is_kibo or false
        if options and (not is_kibo or not U.should_kill_info(einfo, options)) then return end
        local slot = nil
        local mem_in_battle = false
        if mem then
            local ok_sl, sl = pcall(g.invoke, mem, "get_ObjIndex", CFG.none)
            if ok_sl then slot = sl end
            if protected_slots and protected_slots[slot] then return end
            local ok_ib, ib = pcall(g.get, mem, "m_IsInBattle")
            if ok_ib and ib == true then mem_in_battle = true end
        end
        local eff_st = 0
        if is_kibo or not einfo then
            local ok_s1, st1 = false, 0
            if mem then ok_s1, st1 = pcall(g.invoke, mem, "get_SpecialTypeParam", CFG.none) end
            local ok_s2, st2 = pcall(g.invoke, mdata, "get_SpecialTypeParam", CFG.none)
            local st3 = (sync_st and sync_st >= 1 and sync_st <= 5 and slot ~= nil and slot == sync_si) and sync_st or 0
            eff_st = U.effective_special_type(ok_s1 and st1 or 0, ok_s2 and st2 or 0, st3, true)
        end

        seen[entity_id] = true
        results[#results + 1] = {
            wmid = wmid, spawner_id = spawner_id, mem = mem, ment = ment, handle = mhandle,
            data = mdata, ap = ap, entity_id = entity_id,
            cfg_id = cfg_id, slot = slot, pending_total = pending_total,
            name = (einfo and einfo.name) or (is_kibo and "奇波" or "怪物"),
            hp = hp, max_hp = (type(max_hp) == "number" and max_hp > 0) and max_hp or hp,
            is_kibo = is_kibo,
            is_boss = einfo and einfo.is_boss or false,
            catch_ratio = einfo and einfo.catch_ratio,
            is_mythical = U.is_mythical_group(scene.map_id, wmid, spawner_id),
            in_battle = mem_in_battle,
            special_type = eff_st,
            x = mx, y = my, z = mz, d2 = d2
        }
    end

    -- Source 1: WorldMapMgr WorldEnemyGroup units (carries sync SpecialType metadata for open-world & dungeon groups).
    local unit_list = {}
    if resume then
        -- A BREAK retry needs at most one world group plus the live entity lists.
        if resume.wmid then unit_list[1] = world.map_unit(scene, resume.wmid) end
    elseif current_group_id then
        unit_list = nearby_units(scene, current_group_id, px, py, pz, limit_sq, include_current or not options)
    else
        local ok_m, manager = pcall(g.invoke, scene.world, "get_WorldMapMgr", CFG.none)
        local units = ok_m and manager and g.get(manager, "m_AllWorldMapUnits")
        local count = units and g.invoke(units, "get_Count", CFG.none) or 0
        stats.world_units = type(count) == "number" and count or 0
        if count > 0 then
            if scene.array and scene.unit_type then
                local arr = g.invoke(scene.array, "CreateInstance", CFG.array_args, scene.unit_type, count)
                g.invoke(g.invoke(units, "get_Values", CFG.none), "CopyTo", CFG.unit_array, arr, 0)
                for i = 0, count - 1 do
                    unit_list[#unit_list + 1] = g.invoke(arr, "GetValue", CFG.int_arg, i)
                end
            else
                local vals = g.invoke(units, "get_Values", CFG.none)
                local en = vals and g.invoke(vals, "GetEnumerator", CFG.none)
                while en and g.invoke(en, "MoveNext", CFG.none) == true do
                    unit_list[#unit_list + 1] = g.invoke(en, "get_Current", CFG.none)
                end
            end
        end
    end

    if #unit_list > 0 then
        for _, unit in ipairs(unit_list) do
            if unit and tostring(unit) == "Azur.Gameplay.Units.World.WorldEnemyGroup"
                and g.invoke(unit, "IsDispose", CFG.none) ~= true then
                local ok_wmid, wmid = pcall(g.invoke, unit, "get_WorldMapId", CFG.none)
                wmid = ok_wmid and wmid or nil
                local ok_sp, spawner_id = pcall(g.invoke, unit, "get_SpawnerId", CFG.none)
                spawner_id = ok_sp and spawner_id or nil
                local sync_st, sync_si = 0, -1
                if wmid and service then
                    local ok_sd, record = pcall(g.invoke, service, "GetServerData", CFG.int_arg, wmid)
                    local sync = ok_sd and record and g.get(record, "_syncData")
                    if sync then
                        local ok_st, st = pcall(g.invoke, sync, "get_SpecialType", CFG.none)
                        local ok_si, si = pcall(g.invoke, sync, "get_SpecialIndex", CFG.none)
                        if ok_st and type(st) == "number" then sync_st = st end
                        if ok_si and type(si) == "number" then sync_si = si end
                    end
                end
                local ok_grp, grp = pcall(g.invoke, unit, "get_Group", CFG.none)
                local mlist = ok_grp and grp and g.get(grp, "m_EnemyUnitList")
                local mcnt = mlist and g.invoke(mlist, "get_Count", CFG.none) or 0
                local protected_slots = current_group_id and U.live_special_slots(g, unit, ok_grp and grp)
                for i = 0, mcnt - 1 do
                    local mem = g.invoke(mlist, "get_Item", CFG.int_arg, i)
                    if mem and g.invoke(mem, "IsAlive", CFG.none) == true then
                        local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", CFG.none)
                        local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
                        if not (ok_ds and dead_sync == true) and not (ok_rm and removing == true) then
                            local ment, mhandle = U.resolve_monster(g, mem)
                            if ment and mhandle then
                                local mdata = g.get(ment, "data")
                                try_add_monster(wmid, spawner_id, mem, ment, mhandle, mdata, sync_st, sync_si,
                                    current_group_id ~= nil, protected_slots)
                            end
                        end
                    end
                end
            end
        end
    end

    -- Auto mode requires world group metadata to protect synced specials.
    if current_group_id or (resume and seen[resume.entity_id]) then
        table.sort(results, function(a, b) return a.d2 < b.d2 end)
        return results, stats
    end

    -- Source 2: EntityManager m_monsterList & m_kiBoEntityList catch dungeon/wave/summoned/KiBoBoss hostile
    -- entities that are not registered under WorldEnemyGroup.
    local wm_cls = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    local ok_wm, wm = false, nil
    if wm_cls then ok_wm, wm = pcall(g.invoke, wm_cls, "get_Instance", CFG.none) end
    local ok_em, em = false, nil
    if ok_wm and wm then ok_em, em = pcall(g.get, wm, "m_entityManager") end
    if ok_em and em then
        for _, field_name in ipairs({"m_monsterList", "m_kiBoEntityList"}) do
            local ok_ml, mlist = pcall(g.get, em, field_name)
            local ok_mc, mcnt = false, nil
            if ok_ml and mlist then ok_mc, mcnt = pcall(g.invoke, mlist, "get_Count", CFG.none) end
            if ok_mc and type(mcnt) == "number" and mcnt > 0 then
                stats.entity_monsters = stats.entity_monsters + mcnt
                for i = 0, mcnt - 1 do
                    local ok_h, h = pcall(g.invoke, mlist, "get_Item", CFG.int_arg, i)
                    if ok_h and h then
                        local ment, mhandle
                        local ok_iv, is_valid = pcall(g.invoke, h, "IsValid", CFG.none)
                        if ok_iv then
                            if is_valid == true then
                                local ok_ge, ent = pcall(g.invoke, h, "get_entity", CFG.none)
                                if ok_ge and ent then ment, mhandle = ent, h end
                            end
                        else
                            ment = h
                            local ok_bh, bh = pcall(g.invoke, h, "get_BindHandle", CFG.none)
                            mhandle = ok_bh and bh or nil
                        end
                        if ment then
                            local ok_md, mdata = pcall(g.get, ment, "data")
                            if ok_md and mdata then
                                local ok_bu, belong = pcall(g.invoke, mdata, "get_BelongUnit", CFG.none)
                                belong = ok_bu and belong or nil
                                if belong then
                                    -- Multi-wave dungeons reuse the same EnemyUnit slot for later waves: after
                                    -- wave 1 dies the slot stays IsDeadBySyncData / m_IsRemoving while the new
                                    -- wave's live entity (hp > 0) is attached to it. Trust the live entity data
                                    -- and just stop reading slot metadata from the stale belong unit.
                                    local ok_ds, dead_sync = pcall(g.invoke, belong, "IsDeadBySyncData", CFG.none)
                                    local ok_rm, removing = pcall(g.get, belong, "m_IsRemoving")
                                    if (ok_ds and dead_sync == true) or (ok_rm and removing == true) then
                                        stats.stale_belong = (stats.stale_belong or 0) + 1
                                        belong = nil
                                    end
                                end
                                local ok_mw, m_wmid = pcall(g.invoke, mdata, "get_worldMapId", CFG.none)
                                m_wmid = (ok_mw and type(m_wmid) == "number" and m_wmid > 0) and m_wmid or nil
                                try_add_monster(m_wmid, nil, belong, ment, mhandle, mdata, 0, -1, true)
                            end
                        end
                    end
                end
            end
        end
    end

    table.sort(results, function(a, b) return a.d2 < b.d2 end)
    return results, stats
end

function U.extract_entity_id(g, item)
    if type(item) == "number" then
        return item > 0 and item or nil
    end
    if not item then return nil end
    local ok_id, eid = pcall(g.invoke, item, "get_entityId", CFG.none)
    if ok_id and type(eid) == "number" and eid > 0 then return eid end
    local ok_ent, ent = pcall(g.invoke, item, "get_entity", CFG.none)
    if ok_ent and ent then
        local ok_d, data = pcall(g.get, ent, "data")
        if ok_d and data then
            local ok_eid, deid = pcall(g.invoke, data, "get_entityId", CFG.none)
            if ok_eid and type(deid) == "number" and deid > 0 then return deid end
        end
    end
    local ok_d, data = pcall(g.get, item, "data")
    if ok_d and data then
        local ok_eid, deid = pcall(g.invoke, data, "get_entityId", CFG.none)
        if ok_eid and type(deid) == "number" and deid > 0 then return deid end
    end
    return nil
end

local function collect_battle_list_ids(g, list, out)
    if not list then return end
    local ok_c, cnt = pcall(g.invoke, list, "get_Count", CFG.none)
    if not ok_c or type(cnt) ~= "number" or cnt <= 0 then return end
    for i = 0, cnt - 1 do
        local ok_it, item = pcall(g.invoke, list, "get_Item", CFG.int_arg, i)
        if ok_it and item ~= nil then
            local eid = U.extract_entity_id(g, item)
            if eid then out[eid] = true end
        end
    end
end

local function collect_in_battle_entity_ids(scene)
    local g = scene.g
    local eids = {}
    local bm = find_class(scene, "kibo_battle_manager", "Lens.Gameplay.Modules.BigWorld", "BattleManager")
    if bm then
        local ok_bnc, bnc = pcall(g.get, bm, "battleNormalCenter")
        if ok_bnc and bnc then
            for _, method in ipairs({"GetInMyFightMonsterIdList", "GetInBattleMonsterEntityId"}) do
                local ok_l, list = pcall(g.invoke, bnc, method, CFG.none)
                if ok_l and list then collect_battle_list_ids(g, list, eids) end
            end
        end
        local ok_rg, rg = pcall(g.get, bm, "relationGraph")
        if ok_rg and rg then
            local ok_el, elist = pcall(g.invoke, rg, "GetMyPlayerEnemyList", CFG.none)
            if ok_el and elist then collect_battle_list_ids(g, elist, eids) end
        end
    end
    local ok_uib, uib = pcall(g.invoke, scene.world, "get_UIBattleDataMgr", CFG.none)
    if ok_uib and uib then
        local ok_md, mdict = pcall(g.get, uib, "_monsterEntityDict")
        if ok_md and mdict then
            local ok_keys, keys = pcall(g.invoke, mdict, "get_Keys", CFG.none)
            if ok_keys and keys then
                local ok_en, en = pcall(g.invoke, keys, "GetEnumerator", CFG.none)
                if ok_en and en then
                    while true do
                        local ok_n, has_next = pcall(g.invoke, en, "MoveNext", CFG.none)
                        if not ok_n or has_next ~= true then break end
                        local ok_k, key = pcall(g.invoke, en, "get_Current", CFG.none)
                        if ok_k then
                            local eid = U.extract_entity_id(g, key)
                            if eid then eids[eid] = true end
                        end
                    end
                end
            end
        end
    end
    return eids, bm
end

function M.is_protected_special(g, m)
    if m.is_mythical == true then return true end
    if m.special_type and m.special_type > 0 then return true end
    local ok_s1, st1 = false, 0
    if m.mem then ok_s1, st1 = pcall(g.invoke, m.mem, "get_SpecialTypeParam", CFG.none) end
    local ok_s2, st2 = false, 0
    if m.data then ok_s2, st2 = pcall(g.invoke, m.data, "get_SpecialTypeParam", CFG.none) end
    local eff = U.effective_special_type(ok_s1 and st1 or 0, ok_s2 and st2 or 0, m.special_type or 0, true)
    if eff and eff > 0 then
        m.special_type = eff
        return true
    end
    return false
end

function M.find_in_battle_enemies(scene, max_range, fallback_range)
    local range = max_range or 65
    local near_limit_sq = (fallback_range or 25)^2
    local eids, bm = collect_in_battle_entity_ids(scene)
    local has_auth_ids = next(eids) ~= nil
    local g = scene.g

    local function filter_engaged(list)
        local engaged = {}
        for i = 1, #list do
            local m = list[i]
            local matched = (m.entity_id and eids[m.entity_id] == true) or m.in_battle == true
            if not matched and bm and m.handle then
                local ok_ib, in_b = pcall(g.invoke, bm, "IsInBattle", CFG.handle_arg, m.handle)
                if ok_ib and in_b == true then matched = true end
            end
            if matched then
                engaged[#engaged + 1] = m
            end
        end
        return engaged
    end

    local loaded = M.find_loaded_kibos_in_range(scene, range)
    local engaged = filter_engaged(loaded)
    if #engaged == 0 and has_auth_ids and range < 120 then
        loaded = M.find_loaded_kibos_in_range(scene, 120)
        engaged = filter_engaged(loaded)
    end
    if #engaged == 0 and not has_auth_ids then
        for i = 1, #loaded do
            local m = loaded[i]
            if m.d2 and m.d2 <= near_limit_sq then
                engaged[#engaged + 1] = m
            end
        end
    end

    local specials, killable = {}, {}
    for i = 1, #engaged do
        local m = engaged[i]
        if M.is_protected_special(g, m) then
            specials[#specials + 1] = m
        elseif not m.is_kibo or m.d2 <= M.kill_range ^ 2 then
            -- Keep distant attackers visible for escape without attacking a distant Kibo.
            killable[#killable + 1] = m
        end
    end
    return engaged, specials, killable
end

-- CN skillsub_ele_value, AzurPromiliaData 8f6c5dde. Candidate skill/element
-- pairs (high ratios and smaller hits for capture). Resource maps contain UObjectIds
-- as well as integer IDs: validate ownership, level, type and ratio in-game.
CFG.skill_candidates = {
    [101003] = {{10100313, 101003122}, {10100326, 101003131}, {10100313, 101003118}, {10100325, 101003191}, {10100303, 101003037}},
    [101007] = {{10100713, 101007150}, {10100713, 101007120}, {10100713, 101007224}, {10100713, 101007222}, {10100704, 101007152}},
    [101008] = {{10100813, 101008190}, {10100813, 101008084}, {10100813, 101008081}, {10100843, 101008184}, {10100812, 101008033}, {10100801, 101008000}, {10100803, 101008011}},
    [101010] = {{10101013, 101010166}, {10101013, 101010165}, {10101013, 101010204}, {10101013, 101010202}, {10101004, 101010195}},
    [101014] = {{10101422, 101014097}, {10101413, 101014039}, {10101411, 101014003}, {10101404, 101014078}, {10101403, 101014026}},
    [102001] = {{10200113, 102001123}, {10200112, 102001115}, {10200126, 102001138}, {10200111, 102001048}, {10200101, 102001002}},
    [103002] = {{10300213, 103002184}, {10300213, 103002267}, {10300221, 103002170}, {10300213, 103002185}, {10300201, 103002000}},
    [104001] = {{10400113, 104001011}, {10400113, 104001572}, {10400103, 104001610}, {10400103, 104001609}, {10400104, 104001071}},
    [107001] = {{10700113, 107001233}, {10700126, 107001244}, {10700113, 107001241}, {10700113, 107001237}, {10700101, 107001001}},
    [107002] = {{10700213, 107002290}, {10700226, 107002249}, {10700211, 107002125}, {10700202, 107002248}, {10700201, 107002137}},
    [107003] = {{10700326, 107003199}, {10700313, 107003424}, {10700313, 107003150}, {10700310, 107003423}, {10700302, 107003008}},
    [108001] = {{10800113, 108001263}, {10800121, 108001261}, {10800113, 108001266}, {10800110, 108001186}, {10800103, 108001103}},
    [108002] = {{10800213, 108002041}, {10800242, 108002253}, {10800210, 108002253}, {10800210, 108002238}, {10800203, 108002008}},
    [108003] = {{10800342, 108003126}, {10800313, 108003136}, {10800326, 108003132}, {10800311, 108003077}, {10800301, 108003002}},
    [108005] = {{10800513, 108005152}, {10800513, 108005154}, {10800522, 108005086}, {10800513, 108005158}, {10800502, 108005004}},
    [109001] = {{10900110, 109001112}, {10900113, 109001173}, {10900111, 109001288}, {10900113, 109001133}, {10900102, 109001018}},
    [109002] = {{10900241, 109002439}, {10900241, 109002394}, {10900213, 109002371}, {10900241, 109002377}, {10900201, 109002221}},
    [111001] = {{11100126, 111001214}, {11100113, 111001334}, {11100113, 111001333}, {11100113, 111001252}, {11100102, 111001006}},
    [112001] = {{11200126, 112001251}, {11200113, 112001265}, {11200113, 112001261}, {11200112, 112001061}, {11200105, 112001032}},
    [112002] = {{11200226, 112002053}, {11200212, 112002075}, {11200211, 112002022}, {11200213, 112002105}, {11200201, 112002000}},
    [199001] = {{19900113, 199001072}, {19900113, 199001071}, {19900113, 199001130}, {19900113, 199001129}, {19900103, 199001017}},
    [199002] = {{19900213, 199002101}, {19900213, 199002088}, {19900213, 199002119}, {19900213, 199002118}, {19900203, 199002013}},
    [199003] = {{19900326, 199003137}, {19900313, 199003063}, {19900313, 199003061}, {19900313, 199003424}, {19900301, 199003001}},
    [199008] = {{19900813, 199008040}, {19900842, 199008412}, {19900811, 199008034}, {19900826, 199008041}, {19900801, 199008000}},
}
CFG.property_sig = {"System.Int32", "System.Boolean", "System.Collections.Generic.List<System.Int32>"}
CFG.element_value_sig = {"System.Int32", "System.Int32", "System.Int32"}

local function read_call(g, obj, name, sig, ...)
    if not obj then return nil end
    local ok, value = pcall(g.invoke, obj, name, sig or CFG.none, ...)
    if ok then return value end
    return nil
end

-- Follow the actual battle transition. The user's skip-intro setting can
-- take us straight to combat, and not all field Bosses have an intro.
M.boss_wait_timeout = 20
function M.boss_transition(scene, member, watch, clock)
    local g = scene.g
    local bm = find_class(scene, "kibo_battle_manager", "Lens.Gameplay.Modules.BigWorld", "BattleManager")
    local center
    if bm and g.get then
        local ok, value = pcall(g.get, bm, "battleNormalCenter")
        if ok then center = value end
    end
    if center and read_call(g, center, "get_isInSwtichBattle") == true then
        watch.switch_since = watch.switch_since or clock
        if clock - watch.switch_since < M.boss_wait_timeout then return true end
        -- A stuck switch flag must eventually fall back to normal, bounded retries.
        return false
    end
    local resumed = watch.switch_since ~= nil
    watch.switch_since = nil
    if not watch.engaged then
        local in_battle = member.handle and read_call(g, bm, "IsInBattle", CFG.handle_arg, member.handle)
        if in_battle ~= true and member.mem then
            local read, active = pcall(g.get, member.mem, "m_IsInBattle")
            if read and active == true then in_battle = true end
        end
        if in_battle == true or read_call(g, bm, "IsInBossBattle") == true then
            watch.engaged, resumed = true, true
        end
    end
    return false, resumed
end

-- Read a private view of an already loaded damage config. Never edit the
-- shared skill data. Finishers can launch a target when repeated every hit.
local function knockback_cost(g, co, eid)
    local offset = g.get(co, "pointerOffset")
    if type(offset) ~= "number" or offset <= 0 then return end
    local row = g.new(g.find("Azur.Core.MMap", "ConfigTDamageElementParams"), CFG.none)
    g.invoke(row, "set_pointerOffset", CFG.int_arg, offset)
    if not g.invoke(row, "get_isValidConfig", CFG.none)
        or g.invoke(row, "get_elementConfigId", CFG.none) ~= eid then return end
    local kb = g.invoke(row, "get_knockBackParams", CFG.none)
    if g.invoke(row, "get_isModifyKnockBackConfig", CFG.none) and kb and g.invoke(kb, "get_isValidConfig", CFG.none) then
        if g.invoke(kb, "get_active", CFG.none) == false then return 0 end
        return 1 + math.abs(g.invoke(kb, "get_force", CFG.none)) + math.abs(g.invoke(kb, "get_angle", CFG.none))
    end
    return 1 + math.abs(g.invoke(row, "get_knockBackForce", CFG.none))
end

local function ranked_elements(scene, hero, now)
    local candidates = CFG.skill_candidates[hero.cfg]
    if not candidates or not hero.sp then return end
    scene.kibo_ranked = scene.kibo_ranked or {}
    local old = scene.kibo_ranked[hero.cfg]
    if old and old.hero == hero.id and now and now < old.refresh then return old end
    local g = scene.g
    local values = find_class(scene, "kibo_value_table", "Azur.Gameplay.Table", "TDSkillsubEleValueTable")
    local scm = find_class(scene, "kibo_scm_cls", "Lens.Gameplay.Modules.BigWorld", "SkillConfigManager")
    if not values or not scm then return end
    local skills = read_call(g, hero.sp, "get_skills")
    local count = read_call(g, skills, "get_Count")
    if type(count) ~= "number" or count < 1 then return end
    local levels = {}
    for i = 0, math.min(count, 64) - 1 do
        local sk = read_call(g, skills, "get_Item", CFG.int_arg, i)
        local id = read_call(g, sk, "get_id") or read_call(g, sk, "get_skillId")
        if id then levels[id] = read_call(g, sk, "get_skillLevel") end
    end
    local result = {hero = hero.id, refresh = (now or 0) + 5, ratio = {}, owners = {}, knockback = {}, best = 0}
    for _, pair in ipairs(candidates) do
        local sid, eid = pair[1], pair[2]
        local lv = levels[sid]
        if type(lv) == "number" and lv > 0 then
            local row = read_call(g, values, "GetSkillsubEleValue", CFG.element_value_sig, eid, sid, lv)
            local params = read_call(g, row, "get_valueParam")
            local ratio = read_call(g, params, "get_Item", CFG.int_arg, 1)
            if type(ratio) == "number" and ratio > 0 then
                local co = read_call(g, scm, "GetElementExist", CFG.int_arg, eid)
                    or read_call(g, scm, "GetElement", CFG.int_arg, eid)
                local rt = read_call(g, co, "get_runtimeType")
                if read_call(g, rt, "get_Name") == "ConfigTDamageElementParams" then
                    result.owners[eid], result.ratio[eid] = sid, ratio
                    local ok, cost = pcall(knockback_cost, g, co, eid)
                    if ok then result.knockback[eid] = cost end
                    if ratio > result.best or (ratio == result.best
                        and (result.knockback[eid] or math.huge) < (result.knockback[result.preferred] or math.huge)) then
                        result.best, result.preferred = ratio, eid
                    end
                end
            end
        end
    end
    scene.kibo_ranked[hero.cfg] = result
    return result
end

function U.read_hero(g, handle)
    local entity = read_call(g, handle, "get_entity")
    local data = entity and g.get(entity, "data")
    local eid = read_call(g, data, "get_entityId")
    local cfg = read_call(g, data, "get_configId")
    if type(eid) ~= "number" or eid <= 0 or type(cfg) ~= "number" or cfg <= 0 then return end
    return {id = eid, cfg = cfg, data = data, sp = read_call(g, data, "get_skillProperty")}
end

-- A spawn shield or a Break transition can reject a hit from every hero.
-- Keep misses local to this target and give the strongest hero another chance.
local function attack_state(scene, member, now)
    -- Interleaving enemies must preserve each one's lock, pacing and HP history.
    local states = scene.kibo_attack_states or {}
    scene.kibo_attack_states = states
    -- The host clock can be unavailable during initialization.
    scene.kibo_attack_tick = (scene.kibo_attack_tick or 0) + 1
    if scene.kibo_attack_tick % 64 == 0 then
        for key, old in pairs(states) do
            if (now and old.last and now - old.last > 3)
                or scene.kibo_attack_tick - old.used > 128 then
                states[key] = nil
            end
        end
    end
    local id = member.entity_id
    local state = states[id]
    if not state or (now and state.last and now - state.last > 3) then
        state = {failed = {}, misses = 0, tick = 0}
        states[id] = state
    end
    state.used = scene.kibo_attack_tick
    state.elapsed = now and state.last and now - state.last or 1 / 60
    state.last, state.tick = now, state.tick + 1
    return state
end

-- A brief spawn shield normally rejects every skill. Keep the leader for
-- several updates before trying another skill, then another party member.
local function attack_result(state, hero, status, rollback, element)
    if status == "ready" or status == "killed" then state.paced, state.fraction, state.next_hit = nil, nil, nil end
    if status == "damaged" or status == "weakened" or status == "ready" or status == "killed" then
        state.failed[hero], state.misses, state.last_miss, state.tried_alternative = nil, 0, nil, nil
    elseif status == "no_damage" then
        if element and (state.benchmark or 0) > 0 and not rollback then
            -- A failed comparison must not sideline the working attacker.
            state.strikes[element] = {hero = hero, blocked = true, at = state.last, tick = state.tick}
            return "probing"
        end
        state.misses = state.misses + 1
        if state.last_miss ~= hero then
            state.last_miss, state.miss_start, state.streak = hero, state.last, 0
        end
        state.streak = state.streak + 1
        local elapsed = state.last and state.miss_start and state.last - state.miss_start or 0
        local brief = state.streak < 3 or (elapsed > 0 and elapsed < 0.10)
            or (elapsed == 0 and state.streak < 5)
        if not brief then
            if element then
                state.strikes = state.strikes or {}
                state.strikes[element] = {hero = hero, blocked = true, at = state.last, tick = state.tick}
            end
            if element and not state.tried_alternative then
                state.tried_alternative = true
            else
                local previous = state.failed[hero]
                local delay = previous and math.min(0.5, previous.delay * 2) or 0.12
                state.failed[hero] = {delay = delay, until_time = state.last and state.last + delay,
                    until_tick = state.tick + 6}
                state.last_miss, state.tried_alternative = nil, nil
            end
        end
        -- A rollback already indicates a real lock. Never hide sustained
        -- invulnerability from the caller's timeout by rotating attackers.
        if not rollback and state.misses == state.streak and not state.failed[hero] then return "probing" end
    end
    return status
end

function U.due(state, sample, seconds, ticks)
    if state.last and sample.at then return state.last - sample.at >= seconds end
    return state.tick - sample.tick >= ticks
end

-- Compare only validated skills belonging to live members of this formation.
-- Results are local to the enemy. A resistant Boss cannot train the next one.
local function select_strike(state, party, leader)
    local winner, best_id, best_damage = nil, nil, 0
    local trial, trial_id, score, priority = nil, nil, 0, -1
    local preferred = leader.profile and leader.profile.preferred
    local retry_primary = false
    local trials = state.trials_left or 0
    local previous = trials == 1 and state.trial_hero
    for _, hero in ipairs(party) do
        local profile = hero.profile
        if profile and profile.preferred then
            for id, ratio in pairs(profile.ratio) do
                local sample = state.strikes[id]
                if sample and sample.hero ~= hero.id then sample = nil end
                local primary = hero == leader and id == preferred
                if sample and sample.blocked and U.due(state, sample, 0.12, 6) then sample = nil end
                if primary and (not sample or (sample.mean and U.due(state, sample, 0.4, 24))) then
                    retry_primary = true
                elseif sample and sample.mean then
                    if sample.mean > best_damage or (sample.mean == best_damage and primary) then
                        winner, best_id, best_damage = hero, id, sample.mean
                    end
                elseif not sample then
                    -- Use the second comparison for another party member if possible.
                    local power = hero.power * ratio / profile.best
                    local rank = previous and hero.id ~= previous and 1 or 0
                    if rank > priority or (rank == priority and (power > score
                        or (power == score and id == profile.preferred))) then
                        trial, trial_id, score, priority = hero, id, power, rank
                    end
                end
            end
        end
    end
    if retry_primary then
        state.benchmark = best_damage
        leader.element = preferred
        return leader
    end
    if trial and (not winner or trials > 0) then
        state.benchmark = best_damage
        trial.testing = trials > 0
        trial.element = trial_id
        return trial
    end
    if winner then
        winner.element = best_id
        return winner
    end
    -- All ranked skills failed. Permit the existing progressive skill probe.
    leader.probe = true
    return leader
end

local function formation_attacker(scene, pd, active, state, now, compare)
    local g = scene.g
    local formation = g.get(pd, "formationHeroes")
    local keys = read_call(g, formation, "get_Keys")
    local it = read_call(g, keys, "GetEnumerator")
    if not it then return active end
    -- Budget expensive first-time skill reads across frames. Completed profiles
    -- are reused on the next pass, while live HP and battle stats are rechecked.
    local best, score, active_slot = nil, 0, nil
    local retry, retry_score = nil, 0
    local party = compare and state.strikes and {}
    for _ = 1, 8 do
        if not read_call(g, it, "MoveNext") then break end
        local index = read_call(g, it, "get_Current")
        if type(index) == "number" and index >= 0 then
            local slot = read_call(g, formation, "get_Item", CFG.int_arg, index)
            local id = slot and g.get(slot, "heroEntityId")
            if id and id > 0 and not g.get(slot, "disable") then
                local handle = read_call(g, pd, "GetHeroEntity", CFG.int_arg, index)
                local hero = read_call(g, handle, "IsValid") == true and U.read_hero(g, handle)
                local ap = hero and read_call(g, hero.data, "get_aliveProperty")
                local hp = read_call(g, ap, "get_TotalHp")
                if hero and hero.id == id and hero.sp and hp and hp > 0 then
                    local controlled = active and hero.id == active.id
                    if controlled then active_slot = hero end
                    local function stat(key)
                        return read_call(g, ap, "GetBattlePropertyCurrentValue", CFG.property_sig, key, false, nil) or 0
                    end
                    local atk = stat(1)
                    local crit = math.min(1, math.max(0, stat(7) / 10000))
                    local crit_multiplier = math.max(1, stat(8) / 10000)
                    if now and (now_sec(scene) or now) - now >= 0.025 then return nil, "probing" end
                    local profile = ranked_elements(scene, hero, now)
                    local ratio = profile and profile.best > 0 and profile.best / 10000 or 1
                    local bonus = 1 + stat(21) / 10000
                    local power = atk * (1 + crit * (crit_multiplier - 1)) * bonus * ratio
                    if profile and atk > 0 then
                        -- Size a first hit without needing a prior fight. Do not assume
                        -- any reduction from enemy defense, and reserve for crits + buffs.
                        local typed_bonus = math.max(0, stat(25), stat(27)) / 10000
                        local base = atk * (math.max(1, bonus) + typed_bonus) / 10000
                        hero.capture_scale = {base = base, guard = base * math.max(2.5, crit_multiplier) * 2}
                    end
                    local miss = state.failed[id]
                    local cooling = miss and ((now and miss.until_time and now < miss.until_time)
                        or (not now and state.tick < miss.until_tick))
                    if cooling then
                        if power > retry_score then retry, retry_score = hero, power end
                    elseif power > 0 then
                        if party then
                            hero.profile, hero.power = profile, power
                            party[#party + 1] = hero
                        end
                        if power > score or (power == score and controlled) then
                            best, score = hero, power
                        end
                    end
                end
            end
        end
    end
    if party and best then return select_strike(state, party, best) end
    return best or retry or active_slot
end

local function hero_info(scene, state, log, compare)
    local g = scene.g
    local pm = g.invoke(scene.world, "get_playerMgr", CFG.none)
    local pd = pm and g.invoke(pm, "get_myPlayerData", CFG.none)
    local ctrl = pd and g.invoke(pd, "GetPlayerMainControl", CFG.bool_arg, false)
    local active = U.read_hero(g, ctrl)
    if not active then return nil, "no_hero" end
    local ok, selected, pending = pcall(formation_attacker, scene, pd, active, state, now_sec(scene), compare)
    local hero = selected
    if not ok then hero = active end
    if not hero then return nil, pending or "no_hero" end
    scene.kibo_off_field_id = active.id ~= hero.id and hero.id or nil
    local skill = read_call(g, hero.sp, "get_ultraSkillId")
    if not skill or skill <= 0 then skill = read_call(g, hero.sp, "get_attackSkillId") end
    if not skill or skill <= 0 then skill = hero.cfg * 100 + 1 end
    if log and scene.kibo_logged_attacker ~= hero.id then
        scene.kibo_logged_attacker = hero.id
        log(("奇波攻击角色 · %s · %s"):format(tostring(hero.cfg),
            active.id == hero.id and "站场" or "队伍后台"))
    end
    hero.skill_id = skill
    return hero
end

-- Alt alone can warm the skill tables, but never scans targets or sends hits.
function M.prepare_party(scene)
    hero_info(scene, {failed = {}, tick = 0})
end

-- Check live HP of all active (non-disabled) heroes in the current formation.
-- Returns { known = bool, total = int, dead = int, alive = int }.
function M.party_health(scene)
    local out = { known = false, total = 0, dead = 0, alive = 0 }
    if not scene or not scene.g or not scene.world then return out end
    local g = scene.g
    local pm = read_call(g, scene.world, "get_playerMgr")
    local pd = pm and read_call(g, pm, "get_myPlayerData")
    if not pd then return out end

    local em = find_class(scene, "kibo_em_cls", "Lens.Gameplay.Modules.BigWorld", "EntityManager")
    local function inspect_handle(handle, expected_id)
        if not handle or read_call(g, handle, "IsValid") ~= true then return false end
        local hero = U.read_hero(g, handle)
        if not hero then return false end
        if expected_id and expected_id > 0 and hero.id ~= expected_id then return false end
        local ap = read_call(g, hero.data, "get_aliveProperty")
        local hp = ap and read_call(g, ap, "get_TotalHp")
        if type(hp) ~= "number" then
            hp = ap and read_call(g, ap, "get_hp")
        end
        local is_dead = false
        if em and hero.id and hero.id > 0 then
            local ok_d, d = pcall(g.invoke, em, "IsEntityDead", CFG.int_arg, hero.id)
            if ok_d and d == true then is_dead = true end
        end
        if type(hp) == "number" then
            out.total = out.total + 1
            if is_dead or hp <= 0 then
                out.dead = out.dead + 1
            else
                out.alive = out.alive + 1
            end
            return true
        elseif is_dead then
            out.total = out.total + 1
            out.dead = out.dead + 1
            return true
        end
        return false
    end

    local formation = g.get(pd, "formationHeroes")
    local keys = formation and read_call(g, formation, "get_Keys")
    local it = keys and read_call(g, keys, "GetEnumerator")
    if it then
        for _ = 1, 8 do
            if not read_call(g, it, "MoveNext") then break end
            local index = read_call(g, it, "get_Current")
            if type(index) == "number" and index >= 0 then
                local slot = read_call(g, formation, "get_Item", CFG.int_arg, index)
                local id = slot and g.get(slot, "heroEntityId")
                if id and id > 0 and not g.get(slot, "disable") then
                    local handle = read_call(g, pd, "GetHeroEntity", CFG.int_arg, index)
                    inspect_handle(handle, id)
                end
            end
        end
    end

    if out.total == 0 then
        local ctrl = read_call(g, pd, "GetPlayerMainControl", CFG.bool_arg, false)
        inspect_handle(ctrl, nil)
    end
    out.known = out.total > 0
    return out
end

local function flush_battle_info(scene)
    local bs_cls = find_class(scene, "kibo_bs_cls", "", "BattleService")
    if bs_cls then
        pcall(scene.g.invoke, bs_cls, "SendBattleInfoDatas", CFG.bool_arg, true)
    end
end

M.flush_battle_info = flush_battle_info

function U.list_or_array_count(g, seq)
    local ok_l, len = pcall(g.invoke, seq, "get_Length", CFG.none)
    if ok_l and type(len) == "number" then return len, "GetValue" end
    local ok_c, cnt = pcall(g.invoke, seq, "get_Count", CFG.none)
    if ok_c and type(cnt) == "number" then return cnt, "get_Item" end
    return 0, nil
end

local function collect_damage_text_groups(scene)
    local g = scene and scene.g
    local bw_ui = scene and find_class(scene, "kibo_bw_ui_cls", "Lens.Gameplay.Modules.BigWorld.UI", "UIManager")
    if not g or not bw_ui then return nil end
    local ok_inst, ui = pcall(g.get, bw_ui, "p_instance")
    if not ok_inst or not ui then
        scene.kibo_dmg_groups, scene.kibo_dmg_groups_ui = nil, nil
        return nil
    end
    if scene.kibo_dmg_groups and scene.kibo_dmg_groups_ui == ui then
        return scene.kibo_dmg_groups
    end
    local ok_b, blocks = pcall(g.get, ui, "m_blocks")
    if not ok_b or not blocks then return nil end
    local blen, bget = U.list_or_array_count(g, blocks)
    if blen <= 0 or not bget then return nil end
    local groups = {}
    for i = 0, blen - 1 do
        local ok_bi, blk = pcall(g.invoke, blocks, bget, CFG.int_arg, i)
        if ok_bi and blk and tostring(blk):find("DamageTextBlock", 1, true) then
            local ok_r, rends = pcall(g.get, blk, "m_damageTextGroupRenderers")
            if ok_r and rends then
                local rlen, rget = U.list_or_array_count(g, rends)
                for j = 0, rlen - 1 do
                    local ok_ri, rend = pcall(g.invoke, rends, rget, CFG.int_arg, j)
                    if ok_ri and rend then
                        local ok_gr, grp = pcall(g.get, rend, "m_damageTextGroup")
                        if ok_gr and grp then groups[#groups + 1] = grp end
                    end
                end
            end
        end
    end
    if #groups == 0 then return nil end
    scene.kibo_dmg_groups = groups
    scene.kibo_dmg_groups_ui = ui
    return groups
end

-- GetTextCount counts labels. A single 2942 is one label, four glyphs.
-- Bound bridge calls and retain the conservative path for older renderers.
function U.rendered_glyphs(g, group, count)
    if count > 64 then return 240 end
    local data = g.get(group, "m_data")
    if not data or g.invoke(data, "get_Count", CFG.none) ~= count then return nil end
    local sum = 0
    for i = 0, count - 1 do
        local label = g.invoke(data, "get_Item", CFG.int_arg, i)
        local digits = label and g.invoke(label, "get_textCount", CFG.none)
        if type(digits) ~= "number" or digits < 1 then return nil end
        sum = sum + digits
        if sum >= 240 then break end
    end
    return sum
end

local function available_hits(scene, hp)
    -- Reserve 12 characters for each entry already present. For new Boss
    -- hits use the remaining HP digit count plus two decoration characters.
    local function space(occupied)
        if not hp or hp < 1 then return math.max(0, CFG.damage_text_limit - occupied) end
        local width = #("%.0f"):format(hp) + 2
        return math.max(0, math.min(32, math.floor((240 - occupied * 12) / width)))
    end
    local g, used = scene.g, 0
    local groups = collect_damage_text_groups(scene)
    local glyphs = groups and 0
    for _, group in ipairs(groups or {}) do
        local ok, count = pcall(g.invoke, group, "GetTextCount", CFG.none)
        if ok and type(count) == "number" then
            used = math.max(used, count)
            if glyphs then
                local read, size = pcall(U.rendered_glyphs, g, group, count)
                glyphs = read and size and math.max(glyphs, size) or nil
            end
        else
            glyphs = nil
            scene.kibo_dmg_groups, scene.kibo_dmg_groups_ui = nil, nil
        end
    end
    local dtm = find_class(scene, "kibo_dtm_cls", "Lens.Gameplay.Modules.BigWorld", "DamageTextManager")
    if dtm then
        local ok, queue = pcall(g.get, dtm, "damageTextDatas")
        if ok and queue then
            local counted, pending = pcall(g.invoke, queue, "get_Count", CFG.none)
            if counted and type(pending) == "number" then
                if glyphs then
                    -- Pending labels have no measured width yet. Keep room
                    -- for decorations, other combatants and overkill numbers.
                    local occupied = glyphs + 12 * pending
                    return math.max(0, math.floor((240 - occupied) / 12)), used + pending, occupied, queue, pending
                end
                return space(used + pending), used + pending
            end
        end
    end
    return groups and space(used) or CFG.default_max_burst_hits, groups and used
end

-- Compare HP before successive batches, not just the immediate local hit.
-- If the next update keeps restoring the same HP, let the caller's existing
-- phase-lock backoff and timeout run, while still permitting recovery.
local function damage_result(state, hp, now, success)
    if not now then return success end
    local watch = state.damage_watch
    if not watch or now - watch.last > 3 or hp < watch.hp then
        state.damage_watch = {hp = hp, since = now, last = now}
    else
        watch.last = now
        if now - watch.since >= 2 then return "no_damage" end
    end
    return success
end

CFG.text_item_type = "Lens.Gameplay.Modules.BigWorld.UI.DamageTextData"
CFG.text_set_args = {"System.Int32", CFG.text_item_type}
CFG.text_retry_delay = 2

function U.text_timeout(reason)
    local text = tostring(reason)
    return text:find("Lua callback exceeded its 100 ms execution budget", 1, true) ~= nil
        or text:find("Lua callback exceeded CPU budget", 1, true) ~= nil
        or text:find("Lua callback exceeded wall-clock guard", 1, true) ~= nil
end

function U.can_combine_text(scene, queue)
    -- 禁用本地飘字求和合并：避免把多段真实技能伤害合成超大“大数字”显示，统一走原生字形预算平滑流控。
    return false
end

-- Only combine the newly appended numbers of this target. DamageTextData is
-- a struct: get_Item returns a boxed copy. Only its Int32 display value changes.
-- Never edit DamageRecord, unrelated events or numbers already on screen.
local function combine_text(g, batch, target)
    local list, first = batch.list, batch.first
    local count = g.invoke(list, "get_Count", CFG.none)
    if count < first or count > first + batch.room then return false end
    if count <= first + 1 then return true end
    local item, total, original
    for i = first, count - 1 do
        local label = g.invoke(list, "get_Item", CFG.int_arg, i)
        if g.get(label, "receiverEntityId") ~= target then return false end
        local value = g.get(label, "value")
        if type(value) ~= "number" or value == 0 then return false end
        if not item then
            item, total, original = label, value, value
        elseif (value > 0) == (original > 0) then
            total = total + value
        else
            return false
        end
    end
    if math.abs(total) > 2147483647 then return false end
    g.set(item, "value", total)
    if g.get(item, "value") ~= total then return false end
    g.invoke(list, "set_Item", CFG.text_set_args, first, item)
    if g.get(g.invoke(list, "get_Item", CFG.int_arg, first), "value") ~= total then return false end
    local ok, err = pcall(g.invoke, list, "RemoveRange", CFG.two_ints, first + 1, count - first - 1)
    if not ok and g.invoke(list, "get_Count", CFG.none) == count then
        g.set(item, "value", original)
        g.invoke(list, "set_Item", CFG.text_set_args, first, item)
    end
    if not ok and U.text_timeout(err) then error(err, 0) end
    return ok and g.invoke(list, "get_Count", CFG.none) == first + 1
end

-- A different target can append a label mid-batch. Stop this burst and
-- retry only on a fresh queue segment, never overwrite the mixed segment.
local function merge_batch(scene, state, batch, target, log)
    if scene.frame and scene.frame.expired() then return false end
    local ok, merged = pcall(combine_text, scene.g, batch, target)
    if not ok then
        if U.text_timeout(merged) then
            scene.kibo_text_queue = nil
            scene.kibo_combine_retry_at = state.last + CFG.text_retry_delay
            if scene.frame then scene.frame.spent = true end
        else
            scene.kibo_combine_failed = true
        end
        if log then log("DamageTextData: " .. tostring(merged)) end
    elseif not merged then
        state.text_retry_at = state.last + 0.15
    end
    return ok and merged
end

local function hit_budget(scene, now, boss_hp, state, hero, hit_limit)
    if now and state.paced == hero and state.next_hit and now < state.next_hit then
        return nil, "waiting_text"
    end
    local left, occupied, glyphs, queue, pending = available_hits(scene, boss_hp)
    local measured = now and glyphs ~= nil
    if not measured then scene.kibo_flow = nil end
    if left > 0 then
        scene.kibo_text_full_since = nil
        if scene.kibo_combine_retry_at and now and now >= scene.kibo_combine_retry_at then
            scene.kibo_combine_retry_at = nil
        end
        if measured and hit_limit and left >= 2 and not scene.kibo_combine_failed
            and not scene.kibo_combine_retry_at
            and (not state.text_retry_at or now >= state.text_retry_at) and U.can_combine_text(scene, queue) then
            state.text_retry_at = nil
            -- Probe only within real free space. Reuse space after verifying
            -- that this target's own numbers were successfully combined.
            local initial = math.min(left, hit_limit)
            return {left = initial, measured = true, occupied = occupied,
                batch = {list = queue, first = pending, room = left, initial = initial}}
        end
        if measured then
            -- Share one allowance across targets, probes and follow-up hits.
            -- Native numbers last roughly a second. Spread ~190 glyphs over
            -- that interval, leaving headroom below the 240-glyph safety cap.
            local width = occupied > 0 and math.max(4, glyphs / occupied) or 4
            local rate = 190 / width
            if glyphs >= 200 then rate = rate * 0.5 end
            local flow = scene.kibo_flow or {last = now, credit = 2}
            flow.credit = math.min(4, flow.credit + math.max(0, now - flow.last) * rate)
            flow.last = now
            scene.kibo_flow = flow
            left = math.min(left, math.floor(flow.credit))
            if left < 1 then return nil, "waiting_text" end
        end
        return {left = left, occupied = occupied, measured = measured}
    end
    -- A stuck renderer must eventually use the existing no-progress timeout.
    scene.kibo_text_full_since = scene.kibo_text_full_since or now
    if now and now - scene.kibo_text_full_since >= 2 then return nil, "no_damage" end
    return nil, "waiting_text"
end

-- If the job fits in one batch, finish immediately. Otherwise spread
-- Boss hits across updates instead of filling every text slot at once.
-- The native renderer budget is always the hard limit, even after a hitch.
local function boss_batch_limit(state, budget, remaining, dealt, hero)
    state.next_hit = nil
    if budget.measured or not state.last or not budget.occupied or state.elapsed >= 0.12 or dealt <= 0 then return budget.left end
    -- Once pacing, avoid dumping an entire final screenful at the threshold.
    local finish = state.paced == hero and math.min(3, budget.left) or budget.left
    if remaining <= dealt * finish then return budget.left end
    state.paced = hero
    local rate = budget.occupied >= 17 and 30 or (budget.occupied >= 14 and 60 or 96)
    -- On very fast machines a minimum of one hit every frame would still
    -- crowd the renderer. This applies only while a long sequence is running.
    state.next_hit = state.last + 1 / rate - 0.0005
    local allowance = rate * state.elapsed + (state.fraction or 0)
    local hits = math.max(1, math.floor(allowance))
    state.fraction = math.max(0, allowance - hits)
    return math.min(budget.left, hits)
end

-- A temporary zero at a phase boundary should be checked next frame.
-- Back off only for sustained invulnerability; never delay a successful hit.
function M.phase_retry_at(clock, since)
    if clock - since >= 1 then return clock + 0.125 end
    if clock - since >= 0.25 then return clock + 0.05 end
    return nil
end

-- GetRTPCValue has out parameters. Keep reads and writes on the same
-- game Lua binding and use the global overload, never persisted settings.
-- The F prompt can still sound through System SFX with all gameplay buses muted.
-- RTPCValue_Global (1) reads the current mix. Scope 0 returns authored defaults.
M.audio_channels = {"Music_GamePlay", "SFX_GamePlay", "VO_GamePlay", "Music", "SFX", "VO", "SFX_System"}
local audio_names = '{"' .. table.concat(M.audio_channels, '","') .. '"}'
local gameplay_volume_lua = ([[
local ak = CS.AkSoundEngine
local levels = {}
for _, channel in ipairs(%s) do
    local result, volume = ak.GetRTPCValue("RTPC_System_Volume_" .. channel, ak.AK_INVALID_GAME_OBJECT, 0, 1)
    if result ~= CS.AKRESULT.AK_Success or type(volume) ~= "number" then return "" end
    levels[#levels + 1] = tostring(volume)
end
return table.concat(levels, "|")
]]):format(audio_names)

function M.gameplay_volumes(scene)
    local values = run_game_lua(scene, gameplay_volume_lua, "@KogyokuCapture/kibo-audio")
    if type(values) ~= "string" then return nil end
    local levels = {}
    for part in (values .. "|"):gmatch("([^|]*)|") do
        local level = tonumber(part)
        if not level or not (level >= 0 and level <= 100) then return nil end
        levels[#levels + 1] = level
    end
    if #levels == #M.audio_channels then return levels end
end

local apply_volume_lua = [[
local ak = CS.AkSoundEngine
local channels, levels = %s, {%s}
for i, channel in ipairs(channels) do
    local level = levels[i]
    if level and ak.SetRTPCValue("RTPC_System_Volume_" .. channel, level) ~= CS.AKRESULT.AK_Success then
        return false
    end
end
return true
]]

function M.apply_gameplay_volumes(scene, levels)
    local args = {}
    for i = 1, #M.audio_channels do
        args[i] = levels[i] and ("%.9g"):format(levels[i]) or "false"
    end
    local script = apply_volume_lua:format(audio_names, table.concat(args, ","))
    return run_game_lua(scene, script, "@KogyokuCapture/kibo-volume") == true
end

-- Wwise keeps the world battle music state independently of gameplay volume.
-- GetState has an out parameter, so use the game's Lua binding as for RTPCs.
local battle_music_lua = [[
local ak = CS.AkSoundEngine
local result, state = ak.GetState("State_InGameBattleState")
if result ~= CS.AKRESULT.AK_Success or type(state) ~= "number" then return "" end
return state == ak.GetIDFromString("NoneBattle") or state == ak.GetIDFromString("None")
]]

function M.battle_music_idle(scene)
    local idle = run_game_lua(scene, battle_music_lua, "@KogyokuCapture/kibo-battle-music")
    if type(idle) == "boolean" then return idle end
end

CFG.sound_args = {"System.String", "UnityEngine.GameObject", "AK.Wwise.EventCallback",
    "System.Boolean", "System.Boolean"}
function M.end_battle_music(scene)
    local g = scene.g
    local config = g.invoke(g.find("Lens.Gameplay.Modules.BigWorld", "BattleConfigManager"),
        "GetBattleConfigData", CFG.none)
    local events = config and g.get(config, "bgmEnumDic")
    local event = events and g.invoke(events, "get_Item", {"System.String"}, "None")
    if event ~= "Set_State_InGameBattleState_NoneBattle" then return false end
    return g.invoke(g.find("Azur.Gameplay", "GameAudioManager"), "PlaySound", CFG.sound_args,
        event, nil, nil, true, true) ~= nil
end

local function inject_element(scene, elem_id, skill_id, hero_eid, mon_eid)
    local g = scene.g
    local aes_cls = find_class(scene, "kibo_aes_cls", "Lens.Gameplay.Modules.BigWorld", "AliveElementSystem")
    local add_cls = find_class(scene, "kibo_add_elem_cls", "Lens.Gameplay.Modules.BigWorld", "AddElementStruct")
    local verify_cls = find_class(scene, "kibo_verify_cls", "", "CustomBattleVerifyInfo")
    if not aes_cls or not add_cls or not verify_cls then return false end
    scene.kibo_add_def = scene.kibo_add_def or g.get(add_cls, "DEFAULT")
    scene.kibo_verify_def = scene.kibo_verify_def or g.new(verify_cls, CFG.none)
    g.invoke(aes_cls, "InjectElement", CFG.inject_sig,
        elem_id, skill_id, hero_eid, mon_eid, scene.kibo_add_def, scene.kibo_verify_def,
        nil, hero_eid, nil, 0, 0, 0)
    local flow = scene.kibo_flow
    if flow then flow.credit = math.max(0, flow.credit - 1) end
    return true
end

local function collect_hero_skill_ids(g, hcfg, hero_sp, primary_skill_id)
    local primary, others, seen = {}, {}, {}
    local prefix = hcfg and tostring(hcfg) or ""
    local function add_sid(id)
        if type(id) ~= "number" or id <= 0 or seen[id] then return end
        seen[id] = true
        if prefix ~= "" and tostring(id):sub(1, #prefix) == prefix then
            primary[#primary + 1] = id
        else
            others[#others + 1] = id
        end
    end
    add_sid(primary_skill_id)
    if hero_sp then
        local ok_a, atk = pcall(g.invoke, hero_sp, "get_attackSkillId", CFG.none)
        if ok_a then add_sid(atk) end
        local ok_s, skills = pcall(g.invoke, hero_sp, "get_skills", CFG.none)
        local scnt = ok_s and skills and select(2, pcall(g.invoke, skills, "get_Count", CFG.none)) or 0
        if type(scnt) == "number" and scnt > 0 then
            for i = 0, math.min(scnt - 1, 64) do
                local ok_it, sk = pcall(g.invoke, skills, "get_Item", CFG.int_arg, i)
                if ok_it and sk then
                    local ok_id, sid = pcall(g.invoke, sk, "get_skillId", CFG.none)
                    if not ok_id or type(sid) ~= "number" then ok_id, sid = pcall(g.get, sk, "skillId") end
                    if not ok_id or type(sid) ~= "number" then ok_id, sid = pcall(g.invoke, sk, "get_id", CFG.none) end
                    if ok_id then add_sid(sid) end
                end
            end
        end
    end
    -- Prioritize hero's own skills (highest ID / Ultimate first) before shared/generic skills.
    table.sort(primary, function(a, b) return a > b end)
    for i = 1, #others do primary[#primary + 1] = others[i] end
    return primary
end

local function preload_hero_damage_elements(scene, hcfg, hero_sp, primary_skill_id, deadline)
    local g = scene.g
    local scm_cls = find_class(scene, "kibo_scm_cls", "Lens.Gameplay.Modules.BigWorld", "SkillConfigManager")
    if not scm_cls then return false, true end
    scene.kibo_hero_preloaded = scene.kibo_hero_preloaded or {}
    local st = scene.kibo_hero_preloaded[hcfg]
    if not st then
        st = {
            sids = collect_hero_skill_ids(g, hcfg, hero_sp, primary_skill_id),
            idx = 1, seen = {}, hero_eids = {}, done = false
        }
        scene.kibo_hero_preloaded[hcfg] = st
    end
    if st.done then return false, true end

    local limit_t = U.deadline_for(scene, now_sec(scene), CFG.preload_time_budget, deadline)
    local loaded_any = false
    local function load_arr(arr, sid)
        if not arr then return end
        local ok_l, len = pcall(g.invoke, arr, "get_Length", CFG.none)
        if not ok_l or type(len) ~= "number" then return end
        for i = 0, len - 1 do
            local ok_e, eid = pcall(g.invoke, arr, "get_Item", CFG.int_arg, i)
            if ok_e and type(eid) == "number" and eid > 0 and not st.seen[eid] then
                st.seen[eid] = true
                local ok_get, co = pcall(g.invoke, scm_cls, "GetElement", CFG.int_arg, eid)
                if ok_get and co then
                    loaded_any = true
                    if not st.hero_eids[eid] then st.hero_eids[eid] = sid end
                end
            end
        end
    end

    while st.idx <= #st.sids do
        if deadline_reached(scene, limit_t) then
            break
        end
        local sid = st.sids[st.idx]
        st.idx = st.idx + 1
        local ok_rm, rmaps = pcall(g.invoke, scm_cls, "GetSkillResourceMap", CFG.int_arg, sid)
        if ok_rm and rmaps then
            local ok_rl, rlen = pcall(g.invoke, rmaps, "get_Length", CFG.none)
            if ok_rl and type(rlen) == "number" then
                for ri = 0, rlen - 1 do
                    local ok_it, rm = pcall(g.invoke, rmaps, "get_Item", CFG.int_arg, ri)
                    if ok_it and rm then
                        load_arr(select(2, pcall(g.invoke, rm, "get_elements", CFG.none)), sid)
                        load_arr(select(2, pcall(g.invoke, rm, "get_bulletElements", CFG.none)), sid)
                    end
                end
            end
        end
    end
    if st.idx > #st.sids then st.done = true end
    return loaded_any, st.done
end

local function scan_damage_elements_dict(scene, dict, hcfg)
    local g = scene.g
    local ok_cnt, cnt = pcall(g.invoke, dict, "get_Count", CFG.none)
    local cache = scene.kibo_elem_list_cache
    local all
    if cache and ok_cnt and cache.count == cnt then
        all = cache.all
    else
        local keys = g.invoke(dict, "get_Keys", CFG.none)
        local en = keys and g.invoke(keys, "GetEnumerator", CFG.none)
        if not en then return {}, {} end
        all = {}
        while g.invoke(en, "MoveNext", CFG.none) == true do
            local k = g.invoke(en, "get_Current", CFG.none)
            local co = g.invoke(dict, "get_Item", CFG.int_arg, k)
            local rt = co and g.invoke(co, "get_runtimeType", CFG.none)
            local rn = rt and tostring(g.invoke(rt, "get_Name", CFG.none)) or ""
            if rn:find("Damage", 1, true) then
                all[#all + 1] = k
            end
        end
        table.sort(all)
        if ok_cnt then scene.kibo_elem_list_cache = {count = cnt, all = all} end
    end
    local prefix = hcfg and tostring(hcfg) or ""
    local st = hcfg and scene.kibo_hero_preloaded and scene.kibo_hero_preloaded[hcfg]
    local hero_eids = st and st.hero_eids
    local prefix_elems, skill_elems, other_elems = {}, {}, {}
    local profile = scene.kibo_ranked and scene.kibo_ranked[hcfg]
    local ratios = profile and profile.ratio or {}
    local owners = {}
    for eid, sid in pairs(hero_eids or {}) do owners[eid] = sid end
    for _, k in ipairs(all) do
        if not ratios[k] then
            if prefix ~= "" and tostring(k):sub(1, #prefix) == prefix then
                prefix_elems[#prefix_elems + 1] = k
            elseif owners[k] then
                skill_elems[#skill_elems + 1] = k
            else
                other_elems[#other_elems + 1] = k
            end
        end
    end
    for eid in pairs(ratios) do
        owners[eid] = profile.owners[eid]
        prefix_elems[#prefix_elems + 1] = eid
    end
    -- Known, currently equipped high-ratio hits come before unranked IDs.
    table.sort(prefix_elems, function(a, b)
        local ra, rb = ratios[a] or 0, ratios[b] or 0
        if ra ~= rb then return ra > rb end
        local costs = profile and profile.knockback
        local ka, kb = costs and costs[a] or math.huge, costs and costs[b] or math.huge
        if ka ~= kb then return ka < kb end
        return a > b
    end)
    table.sort(skill_elems, function(a, b) return a > b end)
    for i = 1, #skill_elems do prefix_elems[#prefix_elems + 1] = skill_elems[i] end
    return prefix_elems, other_elems, owners
end

local function list_loaded_damage_elements(scene, hcfg, hero_sp, primary_skill_id, deadline)
    local g = scene.g
    local wm_cls = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    local wm = wm_cls and g.invoke(wm_cls, "get_Instance", CFG.none)
    local scm = wm and g.get(wm, "m_skillConfigManager")
    local dict = scm and g.get(scm, "m_elementParamDic")
    if not dict then return {}, {}, nil, true end
    local hero_elems, other_elems, hero_eids = scan_damage_elements_dict(scene, dict, hcfg)
    local ok_cnt, dict_cnt = pcall(g.invoke, dict, "get_Count", CFG.none)
    dict_cnt = (ok_cnt and type(dict_cnt) == "number") and dict_cnt or nil
    local preload_done = true
    -- Freshly entered maps, fast dungeon restarts, or heroes who only cast a basic attack
    -- haven't loaded their full skill kit (including Ultimate/Finisher Damage elements) into
    -- m_elementParamDic yet; pull them on demand once per hero per scene.
    if hcfg then
        local st = scene.kibo_hero_preloaded and scene.kibo_hero_preloaded[hcfg]
        if #hero_elems > 0 and st then st.had_hero_elems = true end
        local shrunk = st and st.dict_count and dict_cnt and dict_cnt < st.dict_count
        if (#hero_elems == 0 and st and st.done and st.had_hero_elems) or shrunk then
            scene.kibo_hero_preloaded[hcfg] = nil
            scene.kibo_elem_list_cache = nil
            if scene.kibo_best_elem then scene.kibo_best_elem[hcfg] = nil end
            if scene.kibo_prev_elem then scene.kibo_prev_elem[hcfg] = nil end
            st = nil
        end
        if not (st and st.done) then
            local loaded_any, done = preload_hero_damage_elements(scene, hcfg, hero_sp, primary_skill_id, deadline)
            preload_done = done
            if loaded_any then
                scene.kibo_elem_list_cache = nil
                hero_elems, other_elems, hero_eids = scan_damage_elements_dict(scene, dict, hcfg)
                ok_cnt, dict_cnt = pcall(g.invoke, dict, "get_Count", CFG.none)
                dict_cnt = (ok_cnt and type(dict_cnt) == "number") and dict_cnt or dict_cnt
            end
            st = scene.kibo_hero_preloaded and scene.kibo_hero_preloaded[hcfg]
            if st then
                if #hero_elems > 0 then st.had_hero_elems = true end
                if dict_cnt then st.dict_count = dict_cnt end
            end
        elseif st and dict_cnt and (not st.dict_count or dict_cnt > st.dict_count) then
            st.dict_count = dict_cnt
        end
    end
    if scene.kibo_off_field_id then
        -- Never attribute an unrelated loaded skill to a background hero.
        other_elems = {}
        for i = #hero_elems, 1, -1 do
            if not (hero_eids and hero_eids[hero_elems[i]]) then table.remove(hero_elems, i) end
        end
    end
    return hero_elems, other_elems, hero_eids, preload_done
end

-- Only use elements mapped to the basic attack or its child skills for
-- calibration. A hero prefix alone can also match ultimates and finishers.
local function basic_hits(scene, sp, elems, owners, deadline)
    local g, hits = scene.g, {}
    if not sp or not owners then return hits end
    local ok, basic = pcall(g.invoke, sp, "get_attackSkillId", CFG.none)
    if not ok or type(basic) ~= "number" or basic <= 0 then return hits end
    local classes = find_class(scene, "kibo_skill_table", "Azur.Gameplay.Table", "TDSkillTable")
    local checked = {[basic] = true}
    for _, eid in ipairs(elems) do
        local sid = owners[eid]
        if sid and classes and checked[sid] == nil then
            if deadline_reached(scene, deadline) then return nil end
            local got, row = pcall(g.invoke, classes, "GetData", CFG.int_arg, sid)
            local parent = got and row and select(2, pcall(g.invoke, row, "get_parentSkill", CFG.none))
            checked[sid] = parent == basic
        end
        if checked[sid] then hits[#hits + 1] = eid end
    end
    table.sort(hits, function(a, b)
        local sa, sb = owners[a], owners[b]
        if sa == sb then return a < b end
        return sa == basic or (sb ~= basic and sa < sb)
    end)
    return hits
end

-- A finishing blow is capped by remaining HP and cannot establish a safe estimate for capture.
local function remember_hit(scene, hero, eid, sid, dealt, after)
    if after <= 0 or dealt <= 0 then return end
    local samples = scene.kibo_hit_samples
    if not samples or samples.hero ~= hero then
        samples = {hero = hero}
        scene.kibo_hit_samples = samples
    end
    local sample = samples[eid]
    if not sample or sample.sid ~= sid or sample.dmg < dealt then
        samples[eid] = {sid = sid, dmg = dealt}
    end
end

-- Only use a table-based estimate when the current party member, skill,
-- level and damage element were all verified and the catch threshold is known.
-- Otherwise retain the measured basic-attack fallback.
local function capture_hits(scene, member, hero, hcfg, skill_id, sp, deadline, scale)
    local hits = {}
    local samples = scene.kibo_hit_samples
    if samples and samples.hero ~= hero then samples = nil end
    local profile = scene.kibo_ranked and scene.kibo_ranked[hcfg]
    if member.is_boss and member.catch_ratio and member.catch_ratio > 0
        and scale and profile and profile.hero == hero then
        for eid, ratio in pairs(profile.ratio) do
            local sid = profile.owners[eid]
            local sample = samples and samples[eid]
            local observed = sample and sample.sid == sid and sample.dmg or 0
            hits[#hits + 1] = {id = eid, sid = sid, power = ratio, knockback = profile.knockback and profile.knockback[eid],
                expected = math.max(scale.base * ratio, observed), guard = math.max(scale.guard * ratio, 2 * observed)}
        end
        if #hits > 0 then return hits end
    end
    if not samples then return nil, "unsafe" end
    local elems, _, owners, done = list_loaded_damage_elements(scene, hcfg, sp, skill_id, deadline)
    if not done then return nil, "probing" end
    local basics = basic_hits(scene, sp, elems, owners, deadline)
    if not basics then return nil, "probing" end
    for _, eid in ipairs(basics) do
        local sample = samples[eid]
        if sample and sample.sid == owners[eid] then
            hits[#hits + 1] = {id = eid, sid = sample.sid, power = sample.dmg, expected = sample.dmg, guard = 2 * sample.dmg}
        end
    end
    if #hits == 0 then return nil, "unsafe" end
    return hits
end

function U.choose_capture_hit(hits, hp, stop_hp, max_hp, preferred)
    local strongest, smallest
    -- Reserve a hard HP margin independently of the desired stopping point.
    -- Step down before the last strong hit would overshoot the threshold.
    local room = hp - stop_hp + max_hp * 0.03
    for _, hit in ipairs(hits) do
        if hp - hit.guard > max_hp * 0.10 then
            if not smallest or hit.guard < smallest.guard then smallest = hit end
            if hit.id == preferred and hit.expected <= room then return hit end
            if hit.expected <= room and (not strongest or hit.power > strongest.power
                or (hit.power == strongest.power and (hit.knockback or math.huge) < (strongest.knockback or math.huge))) then
                strongest = hit
            end
        end
    end
    return strongest or smallest
end

function U.collection_version(g, collection)
    if not collection then return end
    for _, field in ipairs({"_version", "version"}) do
        local ok, value = pcall(g.get, collection, field)
        if ok and type(value) == "number" then return value end
    end
end

-- A new wave can replace a list entry without changing its count.
-- Only inspect the small set of registries until something changes.
local function read_wave_revision(scene)
    local g = scene.g
    local wm = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    local instance = read_call(g, wm, "get_Instance")
    local em = instance and g.get(instance, "m_entityManager")
    if not em then return end
    local monsters = U.collection_version(g, g.get(em, "m_monsterList"))
    local kibos = U.collection_version(g, g.get(em, "m_kiBoEntityList"))
    if not monsters and not kibos then return end
    local manager = read_call(g, scene.world, "get_WorldMapMgr")
    local units = manager and U.collection_version(g, g.get(manager, "m_AllWorldMapUnits"))
    return ("%s/%s/%s"):format(tostring(monsters), tostring(kibos), tostring(units))
end

function M.wave_revision(scene)
    local ok, revision = pcall(read_wave_revision, scene)
    if ok then return revision end
end

-- Observe the target's own damage indexes. A different enemy's updates
-- or the passage of time cannot acknowledge this target's pending hits.
function M.damage_snapshot(g, m)
    local hp = read_call(g, m.ap, "get_hp")
    local total = read_call(g, m.ap, "get_TotalHp")
    if type(hp) ~= "number" or type(total) ~= "number" then return end
    local ok, map = pcall(g.get, m.ap, "m_damageIndexMap")
    return {hp = hp, total = total, version = ok and U.collection_version(g, map) or nil}
end

function M.damage_unchanged(g, m, previous)
    local current = M.damage_snapshot(g, m)
    return current and current.hp == previous.hp and current.total == previous.total
        and current.version == previous.version
end

-- Discount only the frozen prediction identified by the hotkey. Keep
-- counting new hits within the burst and never exceed the current HP.
-- Do not modify the game's damage indexes or the managed health fields.
function M.kill_hp(g, member)
    local total = g.invoke(member.ap, "get_TotalHp", CFG.none)
    if not member.stale_damage then return total end
    if total > 0 then
        member.stale_damage, member.pending_total = nil, nil
        return total
    end
    local actual = g.invoke(member.ap, "get_hp", CFG.none)
    return math.min(actual, total + member.stale_damage), actual
end

local function probe_damage_elements(scene, hero_eid, hcfg, skill_id, member, hero_sp, deadline, budget)
    local g = scene.g
    local mon_eid = member.entity_id
    skill_id = (skill_id and skill_id > 0) and skill_id or (hcfg * 100 + 1)
    local hero_elems, other_elems, hero_eids, preload_done = list_loaded_damage_elements(scene, hcfg, hero_sp, skill_id, deadline)
    scene.kibo_best_elem = scene.kibo_best_elem or {}
    -- Only proven hits are shared. A failed probe on a shielded enemy must
    -- neither skip skills for its neighbors nor restart when they attack.
    local state = scene.kibo_attack_states[mon_eid]
    local cache = state.probe
    if cache and (cache.attacker ~= hero_eid or cache.off_field ~= scene.kibo_off_field_id) then
        cache = nil
    end
    if not cache then cache = scene.kibo_best_elem[hcfg] end
    -- If an ordinary target survives, include a basic attack in the remaining probe.
    if not member.is_boss and preload_done and hero_eids and #hero_elems > 2 then
        local basics = basic_hits(scene, hero_sp, hero_elems, hero_eids, deadline)
        if basics and basics[1] then
            for i = 3, #hero_elems do
                if hero_elems[i] == basics[1] then
                    hero_elems[2], hero_elems[i] = hero_elems[i], hero_elems[2]
                    break
                end
            end
        end
    end

    -- 严禁借用非本角色的 other_elems：只允许使用当前上阵角色自身真实技能的伤害元素，
    -- 若目标处于无敌/锁血导致 0 伤，仅等待或结束本轮探测，绝不回退到其他角色/怪物/系统元素。
    local pool = hero_elems
    local source = "hero"
    if #pool == 0 then
        state.probe = nil
        return (not preload_done), nil
    end

    -- Reset progressive probe cursor if new hero elements loaded,
    -- or a prior full probe exhausted its pool with 0 damage.
    local exhausted_empty = cache ~= nil and cache.probe_done == true and not cache.id
    if not cache
        or cache.source ~= source
        or exhausted_empty
        or cache.elem_count ~= #hero_elems then
        cache = {
            target_id = mon_eid, boss = member.is_boss, attacker = hero_eid, off_field = scene.kibo_off_field_id,
            dmg = 0,
            skill_id = skill_id,
            source = source,
            elem_count = #hero_elems,
            probe_idx = 1,
            probe_done = false
        }
    end

    local start_idx = cache.probe_idx or 1
    local stop_idx = math.min(#pool, start_idx + math.min(CFG.max_probe_per_call, budget.left) - 1)
    cache.probe_idx = start_idx

    local limit_t = U.deadline_for(scene, now_sec(scene), 0.025, deadline)
    local best_id, best_dmg = cache.id, cache.dmg or 0
    for idx = start_idx, stop_idx do
        if deadline_reached(scene, limit_t) then break end
        local before = M.kill_hp(g, member)
        if before <= 0 then break end
        local eid = pool[idx]
        cache.probe_idx = idx + 1
        budget.left = budget.left - 1
        local eid_skill = (hero_eids and hero_eids[eid]) or skill_id
        local ok = pcall(inject_element, scene, eid, eid_skill, hero_eid, mon_eid)
        if ok then
            local after = M.kill_hp(g, member)
            local dealt = before - after
            if dealt > 0 then
                member.last_damage = dealt
                if dealt > best_dmg then
                    best_dmg, best_id = dealt, eid
                    cache.skill_id = eid_skill
                end
                if source == "hero" then remember_hit(scene, hero_eid, eid, eid_skill, dealt, after) end
                local profile = scene.kibo_ranked and scene.kibo_ranked[hcfg]
                if (after <= 0 and not member.is_boss)
                    or (profile and profile.hero == hero_eid and profile.ratio[eid] == profile.best) then
                    -- A validated top-ratio hit already works. Spend the rest of
                    -- this frame on it instead of cycling through weaker moves.
                    cache.probe_idx = #pool + 1
                    break
                end
            end
        end
    end
    cache.probe_done = cache.probe_idx > #pool
    cache.id, cache.dmg = best_id, best_dmg
    if best_id then scene.kibo_best_elem[hcfg] = cache end
    local still_probing = (not preload_done) or (not cache.probe_done)
    state.probe = not best_id and still_probing and cache or nil
    if best_id and scene.kibo_prev_elem then
        scene.kibo_prev_elem[hcfg] = nil
    end
    return still_probing, best_id and cache
end

local function element_still_loaded(scene, elem_id)
    if not elem_id then return false end
    local g = scene.g
    local wm_cls = find_class(scene, "kibo_wm_cls", "Lens.Gameplay.Modules.BigWorld", "WorldManager")
    local wm = wm_cls and g.invoke(wm_cls, "get_Instance", CFG.none)
    local scm = wm and g.get(wm, "m_skillConfigManager")
    local dict = scm and g.get(scm, "m_elementParamDic")
    if not dict then return true end
    local ok_ck, has = pcall(g.invoke, dict, "ContainsKey", CFG.int_arg, elem_id)
    if ok_ck and type(has) == "boolean" then return has end
    local ok_gi, co = pcall(g.invoke, dict, "get_Item", CFG.int_arg, elem_id)
    return ok_gi and co ~= nil
end

local function restore_prev_elem_if_valid(scene, hcfg)
    local prev = scene.kibo_prev_elem and scene.kibo_prev_elem[hcfg]
    if not prev then return end
    scene.kibo_prev_elem[hcfg] = nil
    if prev.id and element_still_loaded(scene, prev.id) then
        scene.kibo_best_elem = scene.kibo_best_elem or {}
        scene.kibo_best_elem[hcfg] = prev
    end
end

local function invalidate_damage(scene, hcfg)
    local prior = scene.kibo_best_elem and scene.kibo_best_elem[hcfg]
    if prior and prior.id then
        scene.kibo_prev_elem = scene.kibo_prev_elem or {}
        scene.kibo_prev_elem[hcfg] = prior
    end
    if scene.kibo_best_elem then scene.kibo_best_elem[hcfg] = nil end
end

-- Resistance can change mid-fight. Two consecutive hits below a quarter
-- of the measured damage warrant a fresh comparison, even with positive HP loss.
local function damage_dropped(scene, hcfg, cache, member, dealt, after)
    local ineffective = dealt * 4 < cache.dmg
        or (cache.target_id ~= member.entity_id and after > dealt * 100)
    cache.low_hits = ineffective and ((cache.low_hits or 0) + 1) or 0
    if cache.low_hits < 2 or after <= dealt then return false end
    invalidate_damage(scene, hcfg)
    return true
end

local function prepare_damage(scene, hero_eid, hcfg, hero_skill_id, member, hero_sp, deadline, budget)
    local cache = scene.kibo_best_elem and scene.kibo_best_elem[hcfg]
    -- A finishing blow is capped by the previous mob's remaining HP. Its
    -- ranking and damage estimate cannot be used to choose hits on a Boss.
    if cache and ((member.is_boss and cache.target_id ~= member.entity_id)
        or (cache.boss and not member.is_boss and cache.target_id ~= member.entity_id)
        or cache.attacker ~= hero_eid or cache.off_field ~= scene.kibo_off_field_id) then
        invalidate_damage(scene, hcfg)
        cache = nil
    end
    local need_probe = scene.kibo_attack_states[member.entity_id].probe ~= nil
        or not cache or not cache.id or not cache.probe_done
    if not need_probe then
        local hero_elems, _, _, preload_done = list_loaded_damage_elements(scene, hcfg, hero_sp, hero_skill_id, deadline)
        cache = scene.kibo_best_elem and scene.kibo_best_elem[hcfg]
        if not cache or not cache.id or not preload_done then
            need_probe = true
        elseif #hero_elems > 0 and ((cache.source ~= "hero" and cache.source ~= "other_fallback") or cache.elem_count ~= #hero_elems) then
            need_probe = true
        end
    end

    if not need_probe then return cache end
    local probing, selected = probe_damage_elements(scene, hero_eid, hcfg, hero_skill_id, member, hero_sp, deadline, budget)
    if selected then return selected end
    if not probing then restore_prev_elem_if_valid(scene, hcfg) end
    return nil, probing and "probing" or "no_damage"
end

-- Learn from uncapped HP loss, not the skill table or the killing blow.
-- Cut short a weak burst so the next update can try a better combination.
local function measure_strike(state, hero, id, dealt, remaining, trial_threshold)
    if remaining <= 0 then return false end
    local samples = state.strikes or {}
    state.strikes = samples
    local sample = samples[id]
    if not sample or sample.hero ~= hero or sample.blocked then
        sample = {hero = hero, count = 0, mean = 0}
        samples[id] = sample
    end
    sample.at, sample.tick = state.last, state.tick
    sample.low = dealt * 4 < sample.mean and (sample.low or 0) + 1 or 0
    if sample.low >= 2 then
        sample.mean, sample.count, sample.low = dealt, 1, 0
        state.trials_left, state.trial_hero = 2, nil
        for _, other in pairs(samples) do
            if other.mean and other.mean > dealt * 2 then
                state.trials_left = 0
                break
            end
        end
        return true
    end
    sample.count = math.min(4, sample.count + 1)
    sample.mean = sample.mean + (dealt - sample.mean) / sample.count
    if sample.count < 2 then return false end
    if state.benchmark and sample.mean * 1.15 < state.benchmark and dealt < state.benchmark then
        return true
    end
    if remaining <= sample.mean * 32 then
        state.trials_left = nil
    elseif state.trials_left == nil and remaining > sample.mean * (trial_threshold or M.kill_burst_hits) then
        state.trials_left, state.trial_hero = 2, nil
        return true
    end
    return false
end

-- EnemyUnit owns the synchronized death flag. A depleted HP bar, a
-- disappearing model or a failed read alone never proves a Kibo died.
function M.death_confirmed(scene, m)
    local g = scene.g
    if not m.mem or read_call(g, m.mem, "IsDeadBySyncData") ~= true then return false end
    -- Guard against a cached EnemyUnit being reused for a different wave.
    local slot = read_call(g, m.mem, "get_ObjIndex")
    if slot ~= nil and m.slot ~= nil and slot ~= m.slot then return false end
    local ok, entity = pcall(U.resolve_monster, g, m.mem)
    if ok and entity then
        local bound, data = pcall(g.get, entity, "data")
        local eid = bound and read_call(g, data, "get_entityId")
        if eid and eid ~= 0 and eid ~= m.entity_id then return false end
    end
    return true
end

function U.depleted(scene, member)
    if member.is_kibo and not M.death_confirmed(scene, member) then return "pending_death" end
    return "killed"
end

function M.burst_kill(scene, member, max_hits, keep_flash, allow_special, log, batch_deadline)
    if scene.frame and scene.frame.expired() then return "probing" end
    if world.map_id(scene) ~= scene.map_id then return "map_changed" end
    -- A second hotkey press must never bypass protection for a Kibo.
    local g = scene.g
    if (not allow_special or member.is_kibo ~= false) and M.is_protected_special(g, member) then
        return "protected"
    end

    local t0 = now_sec(scene)
    local state = attack_state(scene, member, t0)
    state.benchmark = nil
    if member.stale_damage then
        -- An acknowledgement can arrive between frames. Do not count
        -- those attempts as consecutive misses or blacklist the attacker.
        local actual = g.invoke(member.ap, "get_hp", CFG.none)
        local pending = member.pending_recovery
        if pending and M.damage_unchanged(g, member, pending) then return "waiting_sync" end
        member.pending_recovery = nil
        if pending and actual < pending.hp then
            state.misses, state.last_miss, state.tried_alternative = 0, nil, nil
            -- Keep delayed estimates local to this enemy, never to capture.
            state.recovery_hit = {hero = pending.hero, id = pending.id, sid = pending.sid,
                dmg = (pending.hp - actual) / pending.hits}
        elseif pending then
            attack_result(state, pending.hero, "no_damage", false, pending.element)
        end
    else
        member.pending_recovery, state.recovery_hit = nil, nil
    end
    local hero, unavailable = hero_info(scene, state, log, true)
    if not hero then return unavailable end
    local hero_eid, hcfg, hero_skill_id, hero_sp = hero.id, hero.cfg, hero.skill_id, hero.sp
    local element = hero.element

    local hp_start = M.kill_hp(g, member)
    if hp_start <= 0 then return U.depleted(scene, member) end

    local deadline = U.deadline_for(scene, t0, CFG.burst_time_budget, batch_deadline)
    if deadline_reached(scene, deadline) then return "probing" end
    local kill_limit = max_hits or CFG.default_max_burst_hits
    local budget, wait = hit_budget(scene, t0, member.is_boss and hp_start, state, hero_eid, kill_limit)
    if not budget then return wait end
    -- Skill selection can itself deal damage. Include it in single-hit phase checks.
    if member.phase_probe then budget.left = 1 end
    local function result(status, missed)
        if not member.is_boss and not scene.kibo_off_field_id and not element then return status end
        local rollback = status == "no_damage" and M.kill_hp(g, member) < hp_start
        return attack_result(state, hero_eid, status, rollback, missed)
    end
    if deadline_reached(scene, deadline) then return "probing" end
    -- The party profile already validated this skill's owner, level and
    -- loaded damage config. Leave the frame for hits instead of scanning
    -- every loaded skill again. Zero damage still takes the normal retry path.
    local profile = scene.kibo_ranked and scene.kibo_ranked[hcfg]
    local cache, reason
    if not hero.probe and profile and profile.hero == hero_eid and profile.preferred then
        element = element or profile.preferred
        cache = {id = element, skill_id = profile.owners[element],
            source = "hero", target_id = member.entity_id, dmg = 0}
    else
        cache, reason = prepare_damage(scene, hero_eid, hcfg, hero_skill_id, member, hero_sp, deadline, budget)
        if not cache then return result(reason) end
    end
    local elem_id = cache.id
    local skill_id = cache.skill_id
    local before_burst = M.kill_hp(g, member)
    local any_damage = before_burst < hp_start
    local batch = budget.batch
    local probes = batch and (batch.initial - budget.left) or 0
    local function log_burst(hp, attempts)
        if not log or not budget.batch or scene.kibo_logged_burst == hero_eid or (scene.frame and scene.frame.spent) then return end
        scene.kibo_logged_burst = hero_eid
        local ms = ((now_sec(scene) or t0) - t0) * 1000
        log(("奇波首轮 · 伤害元素 %s · %d 次 · HP %.0f -> %.0f · %.1f ms · %s"):format(
            tostring(elem_id), probes + attempts, hp_start, hp, ms,
            (state.text_retry_at or scene.kibo_combine_failed or scene.kibo_combine_retry_at) and "飘字回退" or "快速击杀"))
    end
    local function combine()
        return merge_batch(scene, state, batch, member.entity_id, log)
    end
    if before_burst <= 0 then
        if batch then combine() end
        flush_battle_info(scene)
        return U.depleted(scene, member)
    end
    if batch then
        if probes > 1 and not combine() then
            if any_damage then flush_battle_info(scene) end
            return any_damage and result(damage_result(state, hp_start, t0, "damaged")) or "probing"
        end
        batch.next_merge = math.min(12, batch.room - math.min(1, probes))
        budget.left = kill_limit - probes
    end
    if budget.left <= 0 or deadline_reached(scene, deadline) then
        if any_damage then flush_battle_info(scene) end
        return any_damage and result(damage_result(state, hp_start, t0, "damaged")) or "probing"
    end
    local cap = math.min(budget.left, kill_limit)
    if member.is_boss and not budget.measured and any_damage and member.last_damage then
        cap = math.min(cap, math.max(0, boss_batch_limit(state, budget, before_burst, member.last_damage, hero_eid) - 1))
        if cap == 0 then
            flush_battle_info(scene)
            return result(damage_result(state, hp_start, t0, "damaged"))
        end
    end
    -- Dynamically compute hits needed from remaining HP so high-HP Bosses die in minimal frames
    -- (capped by both cap and the shared real-time frame deadline so we never hit the 100 ms limit).
    local est_dmg = cache.dmg
    local target_hits = (est_dmg > 0) and math.max(1, math.min(cap, math.ceil(before_burst / est_dmg) + 1)) or cap
    local unflushed, i, attempts, delayed = 0, 1, 0, false
    while i <= target_hits do
        if batch and i > batch.next_merge then
            if not combine() then
                batch = nil
                break
            end
            batch.next_merge = i - 1 + math.min(12, batch.room - 1)
        end
        if i > 1 and i % 2 == 1 and deadline_reached(scene, deadline) then
            break
        end
        local cur = M.kill_hp(g, member)
        if cur <= 0 then
            flush_battle_info(scene)
            return U.depleted(scene, member)
        end
        local ok, sent = pcall(inject_element, scene, elem_id, skill_id, hero_eid, member.entity_id)
        if not ok or not sent then break end
        attempts = i
        -- Count only real attempts. A full renderer or a spent frame must
        -- not consume one of the two comparisons allowed per phase.
        if i == 1 and hero.testing then
            state.trials_left, state.trial_hero = state.trials_left - 1, hero_eid
        end
        local after = M.kill_hp(g, member)
        if after < cur then
            any_damage = true
            unflushed = unflushed + 1
            local dealt = cur - after
            member.last_damage = dealt
            if cache.source == "hero" then remember_hit(scene, hero_eid, elem_id, skill_id, dealt, after) end
            if element then
                if measure_strike(state, hero_eid, element, dealt, after) then break end
            elseif damage_dropped(scene, hcfg, cache, member, dealt, after) then break end
            if i == 1 then
                if member.is_boss and before_burst == hp_start then
                    cap = math.min(cap, boss_batch_limit(state, budget, before_burst, dealt, hero_eid))
                end
                -- Refine total hits from actual observed per-hit damage on this target.
                target_hits = math.min(cap, 1 + math.ceil(after / dealt) + 1)
            end
            if unflushed >= CFG.flush_every_hits then
                flush_battle_info(scene)
                unflushed = 0
            end
        elseif member.stale_damage and not any_damage and cache.source == "hero" then
            -- A frozen prediction may not move until the next server update.
            -- Only batch a measured hit from this hero and skill. Unproven
            -- hits and unacknowledged retries stay single, even on rapid taps.
            delayed = true
            local samples = scene.kibo_hit_samples
            local sample = samples and samples.hero == hero_eid and samples[elem_id]
            local prior = state.recovery_hit
            if not sample and prior and prior.hero == hero_eid and prior.id == elem_id then sample = prior end
            if sample and sample.sid == skill_id and sample.dmg > 0 and state.misses == 0 then
                target_hits = math.min(cap, CFG.recovery_batch_hits, math.ceil(cur / sample.dmg))
            else
                break
            end
        elseif i == 1 and not any_damage then
            if element then
                -- Do not fan out into a full probe on the first shielded hit.
                return result("no_damage", element)
            end
            invalidate_damage(scene, hcfg)
            if batch then budget.left = math.min(budget.left, batch.room) end
            budget.left = budget.left - 1
            local retry, status = prepare_damage(scene, hero_eid, hcfg, hero_skill_id, member, hero_sp, deadline, budget)
            if not retry then return result(status) end
            if batch then combine() end
            flush_battle_info(scene)
            if M.kill_hp(g, member) <= 0 then return U.depleted(scene, member) end
            return result(damage_result(state, hp_start, t0, "damaged"))
        else
            -- Same element dealt 0 after dealing damage earlier in this frame: target hit an HP lock / invulnerability threshold.
            break
        end
        if after <= 0 then
            if batch then combine() end
            flush_battle_info(scene)
            log_burst(after, attempts)
            return U.depleted(scene, member)
        end
        i = i + 1
    end
    if batch and (any_damage or delayed) then combine() end
    if delayed and not any_damage then
        local pending = M.damage_snapshot(g, member)
        flush_battle_info(scene)
        if not pending then return "pending_death" end
        pending.hero, pending.element, pending.id, pending.sid = hero_eid, element, elem_id, skill_id
        pending.hits = attempts
        member.pending_recovery = pending
        return "waiting_sync"
    end
    if any_damage then
        flush_battle_info(scene)
        if log and scene.kibo_logged_burst ~= hero_eid then log_burst(M.kill_hp(g, member), attempts) end
    end
    return any_damage and result(damage_result(state, hp_start, t0, "damaged")) or result("no_damage")
end

function M.weaken_for_catch(scene, member, gentle, log, batch_deadline, max_hits)
    if scene.frame and scene.frame.expired() then return "probing" end
    if world.map_id(scene) ~= scene.map_id then return "map_changed" end
    local g = scene.g
    local t0 = now_sec(scene)
    local state = attack_state(scene, member, t0)
    local compare = not gentle and member.is_boss and member.catch_ratio and member.catch_ratio > 0
    state.benchmark = nil
    local hero, unavailable = hero_info(scene, state, log, compare)
    if not hero then return unavailable end
    local hero_eid, hcfg, hero_skill_id, hero_sp, scale = hero.id, hero.cfg, hero.skill_id, hero.sp, hero.capture_scale
    local ap = member.ap
    local hp = g.invoke(ap, "get_TotalHp", CFG.none)
    local max_hp = member.max_hp
    if not max_hp or max_hp <= 0 or hp > max_hp then return "unsafe" end
    -- Respect the actual catch threshold even if the game has not updated
    -- its rejection reason yet. Never label unconfirmed eligibility as ready.
    local stop_hp = max_hp * math.max(0.12, member.catch_ratio or 0)
    local function stop_reason(cur)
        if cur <= 0 or not member.data then return "unsafe" end
        local reject = M.check_catch_reject(scene, member.data)
        if reject == CFG.catch_reject_none then return "ready" end
        if reject ~= CFG.catch_reject_hp_above or cur <= stop_hp then return "unsafe" end
    end
    local stopped = stop_reason(hp)
    if stopped then return stopped end

    local deadline = U.deadline_for(scene, t0, CFG.weaken_time_budget, batch_deadline)
    if deadline_reached(scene, deadline) then return "probing" end
    local hit_limit = math.min(max_hits or M.kill_burst_hits, gentle and 8 or M.kill_burst_hits)
    local budget, wait = hit_budget(scene, t0, member.is_boss and hp, state, hero_eid, hit_limit)
    if not budget then
        if log and t0 and wait == "waiting_text" then member.text_since = member.text_since or t0 end
        return wait
    end
    if log and member.text_since and t0 then
        member.text_wait = (member.text_wait or 0) + t0 - member.text_since
        member.text_since = nil
    end
    local hits, reason = capture_hits(scene, member, hero_eid, hcfg, hero_skill_id, hero_sp, deadline, scale)
    if not hits then
        if log and reason == "unsafe" then
            log(("【%s】缺少安全压血数据，角色 %s，目标 %s，血量 %.0f/%.0f，星结比例 %s"):format(
                member.name or "Boss", tostring(hcfg), tostring(member.cfg_id), hp, max_hp, tostring(member.catch_ratio)))
        end
        return reason
    end
    -- Share the kill path's display capacity, never its finishing logic.
    -- Each next hit still needs a fresh HP, eligibility and safety check.
    local batch = budget.batch
    local limit = batch and hit_limit or math.min(budget.left, hit_limit)
    local next_merge = batch and math.min(12, batch.room)
    -- Compare only ranked skills and only if they pass the capture guard.
    -- A deliberate small finishing hit must not train the resistance model.
    local profile = compare and scale and scene.kibo_ranked and scene.kibo_ranked[hcfg]
    local ranked = profile and profile.hero == hero_eid and (hero.element or profile.preferred)
    local missed
    local initial_misses = log and not member.weaken_logged and (member.zero_hits or 0)
    local unflushed, attempts = 0, 0
    for i = 1, limit do
        if batch and i > next_merge then
            if not merge_batch(scene, state, batch, member.entity_id, log) then
                batch = nil
                break
            end
            next_merge = i - 1 + math.min(12, batch.room - 1)
        end
        if deadline_reached(scene, deadline) then
            if attempts == 0 then return "probing" end
            break
        end
        local cur = g.invoke(ap, "get_TotalHp", CFG.none)
        if stop_reason(cur) then break end
        local hit = U.choose_capture_hit(hits, cur, stop_hp, max_hp, ranked)
        if not hit then
            if attempts == 0 then return "unsafe" end
            break
        end
        local ok, sent = pcall(inject_element, scene, hit.id, hit.sid, hero_eid, member.entity_id)
        if not ok or not sent then break end
        attempts = i
        if i == 1 and hero.testing then
            state.trials_left, state.trial_hero = state.trials_left - 1, hero_eid
        end
        local after = g.invoke(ap, "get_TotalHp", CFG.none)
        if after < cur then
            unflushed = unflushed + 1
            local dealt = cur - after
            member.last_damage = dealt
            if log and not member.weaken_logged then
                member.weaken_logged = true
                local now = now_sec(scene)
                local delay = now and member.pressed_at and (" · 按键至首击 %.0f ms"):format((now - member.pressed_at) * 1000) or ""
                log(("【%s】压血首击 · 技能 %s · 伤害元素 %s · 扣血 %.0f · 剩余 %.0f/%.0f%s"):format(
                    member.name or "Boss", tostring(hit.sid), tostring(hit.id), dealt, after, max_hp, delay))
            end
            hit.guard = math.max(hit.guard, 2 * dealt)
            hit.expected = math.max(hit.expected, dealt)
            if i == 1 and member.is_boss and not batch then
                limit = math.min(limit, boss_batch_limit(state, budget, hp - stop_hp, dealt, hero_eid))
            end
            remember_hit(scene, hero_eid, hit.id, hit.sid, dealt, after)
            if hit.id == ranked and measure_strike(state, hero_eid, hit.id, dealt, after - stop_hp,
                2 * M.kill_burst_hits) then break end
            if unflushed >= CFG.flush_every_hits then
                flush_battle_info(scene)
                unflushed = 0
            end
            if i >= limit then break end
        else
            -- Never stack additional hits on an unconfirmed HP change.
            member.zero_hits = (member.zero_hits or 0) + 1
            if i == 1 and hit.id == ranked then missed = ranked end
            break
        end
    end
    if batch and attempts > 0 then merge_batch(scene, state, batch, member.entity_id, log) end
    local hp_after = g.invoke(ap, "get_TotalHp", CFG.none)
    if hp_after < hp then flush_battle_info(scene) end
    if initial_misses and member.weaken_logged and t0 then
        local mode = batch and not state.text_retry_at and not scene.kibo_combine_failed
            and not scene.kibo_combine_retry_at and "合并飘字" or "逐条飘字"
        log(("【%s】压血首轮 · %d 次 · HP %.0f -> %.0f · %.1f ms · %s · 首击前零伤 %d 次"):format(
            member.name or "Boss", attempts, hp, hp_after, ((now_sec(scene) or t0) - t0) * 1000,
            mode, initial_misses))
    end
    stopped = stop_reason(hp_after)
    if stopped then return attack_result(state, hero_eid, stopped) end
    local status = hp_after < hp and damage_result(state, hp, t0, "weakened") or "no_damage"
    return attack_result(state, hero_eid, status, hp_after < hp, missed)
end

-- Star-Knot card selection: follow kogyoku.capture's special_card_priority + shiny_prismatic + fallback_hand_card.
CFG.card_default_names = {
    [1000001] = "普通星结卡", [1000002] = "奇特星结卡", [1000003] = "珍贵星结卡", [1000004] = "闪耀星结卡",
    [1000005] = "鎏光星结卡", [1000006] = "卓然星结卡", [1000007] = "精美星结卡", [1000008] = "出众星结卡",
    [1000009] = "无瑕星结卡", [1000091] = "幻彩星结卡",
}

function M.has_custom_shiny_rule(card_opts)
    return planner and planner.has_custom_shiny_rule and planner.has_custom_shiny_rule(card_opts) == true or false
end

function M.best_catch_card(scene, card_opts, special_type, pet_id)
    local g = scene.g
    local bag = g.invoke(scene.world, "get_BagMgr", CFG.none)
    local balls = bag and g.invoke(bag, "GetAllCapturePetBall", CFG.none)
    if not balls then return nil, "no_bag" end
    local pcm_cls = find_class(scene, "kibo_pcm_cls", "Lens.Gameplay.Modules.BigWorld", "PetCatchManager")
    local cnt = g.invoke(balls, "get_Count", CFG.none) or 0
    local cards_map, by_id = {}, {}
    for i = 0, cnt - 1 do
        local b = g.invoke(balls, "get_Item", CFG.int_arg, i)
        if b then
            local num = g.get(b, "num") or 0
            local id = g.get(b, "id")
            if type(id) == "number" and id > 0 and num > 0 then
                local bt = pcm_cls and g.invoke(pcm_cls, "GetBallTypeByItemId", CFG.uint_arg, id)
                if bt and bt > 0 then
                    local q = g.get(b, "quality")
                    local name = g.get(b, "name")
                    cards_map[id] = num
                    by_id[id] = {
                        id = id,
                        num = num,
                        quality = q,
                        ball_type = bt,
                        name = (type(name) == "string" and name ~= "") and name or (CFG.card_default_names[id] or ("星结卡#" .. tostring(id))),
                    }
                end
            end
        end
    end
    local opts = card_opts or {}
    local cur_ball = tonumber(opts.cur_ball) or 0
    local mon = {
        special = (type(special_type) == "number" and special_type > 0) and special_type or 1,
        pet_id = tonumber(pet_id) or 0,
        is_boss = false,
        rare = false,
    }
    local picked_id, reason = planner.pick_ball(mon, cards_map, cur_ball, opts)
    if picked_id and picked_id > 0 and by_id[picked_id] then
        return by_id[picked_id], reason
    end
    return nil, reason
end

M.best_purple_card = M.best_catch_card

local pet_box_full_lua = [[
if not L_PetStore then return false end
if L_PetStore.getAllPetBoxIsFull and L_PetStore:getAllPetBoxIsFull() then return true end
if L_PetStore.getPetCountIsOverBox and L_PetStore:getPetCountIsOverBox() then return true end
if L_PetStore.checkPetBoxCanAdd and L_PetStore:checkPetBoxCanAdd() == false then return true end
return false
]]

function M.pet_count(scene)
    if not scene or not scene.g or not scene.world then return nil end
    local g = scene.g
    local ok_pm, pmgr = pcall(g.invoke, scene.world, "get_petMgr", CFG.none)
    if not ok_pm or not pmgr then return nil end
    local ok_cnt, cnt = pcall(g.invoke, pmgr, "GetPetListCount", CFG.none)
    return (ok_cnt and type(cnt) == "number") and cnt or nil
end

function M.pet_box_full(scene, force)
    if not scene or not scene.g or not scene.world then return false end
    local g = scene.g
    local ok_pm, pmgr = pcall(g.invoke, scene.world, "get_petMgr", CFG.none)
    local pet_count
    if ok_pm and pmgr then
        local ok_can, can_catch = pcall(g.invoke, pmgr, "CheckCanCatchPet", CFG.none)
        if ok_can and can_catch == false then
            scene.kibo_box_full_cache = nil
            return true
        end
        local ok_cnt, cnt = pcall(g.invoke, pmgr, "GetPetListCount", CFG.none)
        if ok_cnt and type(cnt) == "number" then
            pet_count = cnt
        end
    end
    local now = now_sec(scene)
    local cache = not force and scene.kibo_box_full_cache
    if cache and pet_count ~= nil and cache.pet_count == pet_count
        and (not now or not cache.at or (now - cache.at) < CFG.pet_box_cache_ttl) then
        return cache.full
    end
    local ok_lua, full = pcall(run_game_lua, scene, pet_box_full_lua, "@KogyokuCapture/kibo-box-full")
    local is_full = ok_lua and full == true
    if ok_lua and pet_count ~= nil then
        scene.kibo_box_full_cache = {pet_count = pet_count, full = is_full, at = now}
    else
        scene.kibo_box_full_cache = nil
    end
    return is_full
end

function M.catch_allowed(scene)
    local pcm_cls = find_class(scene, "kibo_pcm_cls", "Lens.Gameplay.Modules.BigWorld", "PetCatchManager")
    -- Only an explicit false means a fight-only scene. An unavailable
    -- manager must not turn a catchable world Boss into a kill target.
    local allowed = read_call(scene.g, pcm_cls, "IsCurrentScenePetCatchAllowed")
    if type(allowed) == "boolean" then return allowed end
    return nil
end

function M.has_catch_count(scene, mdata)
    if not mdata then return true end
    local g = scene.g
    local ok_nc, not_catchable = pcall(g.invoke, mdata, "NotCanBePetcatchType", CFG.none)
    if ok_nc and not_catchable == true then return false end
    local ok_ct, catch_type = pcall(g.invoke, mdata, "get_CatchType", CFG.none)
    if not ok_ct or type(catch_type) ~= "number" then return true end
    local ok_p, pcm = pcall(g.invoke, scene.world, "get_PetCatchManagerMgr", CFG.none)
    if not ok_p or not pcm then return true end
    local ok_hm, has_cnt = pcall(g.invoke, pcm, "HasMythicalBeastPetCatchCount", CFG.catch_type_sig, catch_type)
    if ok_hm and has_cnt == false then return false end
    return true
end

function M.check_catch_reject(scene, mdata)
    local pcm_cls = find_class(scene, "kibo_pcm_cls", "Lens.Gameplay.Modules.BigWorld", "PetCatchManager")
    if not pcm_cls or not mdata then return -1 end
    -- A type restriction or exhausted weekly count can be masked by
    -- another rejection (including high HP). Check the instance first.
    if not M.has_catch_count(scene, mdata) then return CFG.catch_reject_mythical_limit end
    return read_call(scene.g, pcm_cls, "CheckCatchRejectReason", CFG.reject_sig, mdata) or -1
end

local request_card_lua = [[
local state = {done = false, key = 0, err = -1}
rawset(_G, %q, state)
L_Net:sendMessage(MsgGenCode.CSProtoCatchPetCard, {
    item_id = %d,
    is_create = true,
    client_param = 1
}, function(rsp, err)
    state.done = true
    state.err = err or 0
    state.key = rsp and (rsp.catch_key or rsp.catchKey) or 0
end)
return true
]]

local poll_card_lua = [[
local s = rawget(_G, %q)
if not s or not s.done then return "pending" end
return string.format("%%s|%%s", tostring(s.err or 0), tostring(s.key or 0))
]]

local clear_card_lua = [[
rawset(_G, %q, nil)
return true
]]

function M.request_catch_card(scene, item_id)
    return run_game_lua(scene, request_card_lua:format(CFG.catch_state_key, item_id), "@KogyokuCapture/kibo-catch-card") == true
end

function M.poll_catch_card(scene)
    local raw = run_game_lua(scene, poll_card_lua:format(CFG.catch_state_key), "@KogyokuCapture/kibo-catch-poll")
    if not raw or raw == "pending" then return "pending" end
    local err_s, key_s = tostring(raw):match("^([^|]+)|([^|]+)$")
    local err, key = tonumber(err_s) or -1, tonumber(key_s) or 0
    if err == 0 and key > 0 then return "ready", key end
    return "error", err
end

function M.clear_catch_card(scene)
    pcall(run_game_lua, scene, clear_card_lua:format(CFG.catch_state_key), "@KogyokuCapture/kibo-catch-clear")
end

function M.hit_catch_monster(scene, handle, ball_type, catch_key)
    local g = scene.g
    local pcm = g.invoke(scene.world, "get_PetCatchManagerMgr", CFG.none)
    if not pcm then return "no_manager" end
    local res = g.invoke(pcm, "OnBulletHitMonster", CFG.hit_monster_sig, handle, ball_type, catch_key)
    if res == 0 then return "accepted" end
    pcall(g.invoke, pcm, "SendBackCatchCard", CFG.refund_sig, ball_type, catch_key)
    return "rejected", res
end

function M.refund_catch_card(scene, ball_type, catch_key)
    local g = scene.g
    local pcm = g.invoke(scene.world, "get_PetCatchManagerMgr", CFG.none)
    if pcm and ball_type and catch_key and catch_key > 0 then
        pcall(g.invoke, pcm, "SendBackCatchCard", CFG.refund_sig, ball_type, catch_key)
    end
end

function M.is_catching(scene, handle)
    local g = scene.g
    local pcm = g.invoke(scene.world, "get_PetCatchManagerMgr", CFG.none)
    if not pcm or not handle then return false end
    return g.invoke(pcm, "IsTargetPerforming", CFG.handle_arg, handle) == true
end

function U.dict_int_lookup(g, dict, key)
    if not dict or type(key) ~= "number" or key <= 0 then return false, nil end
    local ok_has, has = pcall(g.invoke, dict, "ContainsKey", CFG.int_arg, key)
    if not ok_has or has ~= true then return false, nil end
    local ok_val, val = pcall(g.invoke, dict, "get_Item", CFG.int_arg, key)
    if not ok_val then return false, nil end
    return true, val
end

function U.collection_non_empty(g, col)
    if not col then return false end
    local ok_c, cnt = pcall(g.invoke, col, "get_Count", CFG.none)
    return ok_c and type(cnt) == "number" and cnt > 0
end

function M.catch_state(scene, handle, entity_id)
    local performing = M.is_catching(scene, handle)
    if not scene or not scene.g or not scene.world then
        return performing and "performing" or "idle", performing
    end
    local g = scene.g
    local ok_pcm, pcm = pcall(g.invoke, scene.world, "get_PetCatchManagerMgr", CFG.none)
    if not ok_pcm or not pcm then
        return performing and "performing" or "idle", performing
    end
    -- OnRealTimePerformEnd calls UnmarkPerformingByEntityId BEFORE SendRealTimeCatchPlayOver
    -- finishes its server round-trip; stay busy while catch/PlayOver RPCs are pending.
    local ok_po, po_set = pcall(g.get, pcm, "m_realTimePendingPlayOverSet")
    local ok_pc, pc_dict = pcall(g.get, pcm, "m_realTimePendingCatchDict")
    local busy = performing
        or (ok_po and U.collection_non_empty(g, po_set))
        or (ok_pc and U.collection_non_empty(g, pc_dict))
    if type(entity_id) == "number" and entity_id > 0 then
        local ok_gd, guid_dict = pcall(g.get, pcm, "m_realTimeEntityToPetGuidDict")
        if ok_gd and guid_dict then
            local has_guid, pguid = U.dict_int_lookup(g, guid_dict, entity_id)
            if has_guid and pguid ~= nil and pguid ~= 0 and tostring(pguid) ~= "0" then
                return "succeeded", busy
            end
        end
        local ok_sc, succ_dict = pcall(g.get, pcm, "m_performSuccessCache")
        if ok_sc and succ_dict then
            local has_succ, succ = U.dict_int_lookup(g, succ_dict, entity_id)
            if has_succ and succ == true then
                return "succeeded", busy
            end
        end
    end
    if busy then return "performing", true end
    if type(entity_id) == "number" and entity_id > 0 then
        local ok_sc, succ_dict = pcall(g.get, pcm, "m_performSuccessCache")
        if ok_sc and succ_dict then
            local has_succ, succ = U.dict_int_lookup(g, succ_dict, entity_id)
            if has_succ and succ == false then
                return "failed", false
            end
        end
    end
    return "idle", false
end

function M.dismiss_pet_reward(scene)
    local g = scene.g
    local ui = scene.ui or find_class(scene, "ui", "Azur.Gameplay.UI", "UIManager")
    if not ui then return false end
    if g.invoke(ui, "IsPageShowed", CFG.str_arg, "pageGetPet") then
        run_game_lua(scene, [[L_UI:close("pageGetPet"); return true]], "@KogyokuCapture/close-get-pet")
        return true, "pageGetPet"
    end
    if g.invoke(ui, "IsPageShowed", CFG.str_arg, "pageReward") then
        run_game_lua(scene, [[L_UI:close("pageReward"); return true]], "@KogyokuCapture/close-kibo-reward")
        return true, "pageReward"
    end
    for _, pname in ipairs(CFG.diff_popup_pages) do
        local ok_s, showed = pcall(g.invoke, ui, "IsPageShowed", CFG.str_arg, pname)
        if ok_s and showed == true then
            pcall(run_game_lua, scene,
                string.format([=[if L_UI and L_UI.close then pcall(function() L_UI:close(%q) end) end; return true]=], pname),
                "@KogyokuCapture/close-diff-popup")
            return true, pname
        end
    end
    return false
end

-- 只读战斗状态检查：用于决定切地图难度前是否需要先传回安全主城脱战。
function M.in_battle(scene)
    if not scene or not scene.g or not scene.world then return false, nil end
    local g = scene.g
    local bm = find_class(scene, "kibo_battle_mgr", "Lens.Gameplay.Modules.BigWorld", "BattleManager")
    if bm then
        for _, method in ipairs({"IsInFieldBattle", "IsInBossBattle", "IsInKiBoBattle", "IsBossFight"}) do
            local ok, val = pcall(g.invoke, bm, method, CFG.none)
            if ok and val == true then return true, method end
        end
        local ok_c, center = pcall(g.get, bm, "battleNormalCenter")
        if ok_c and center then
            local ok_bc, bc = pcall(g.get, center, "battleCount")
            if ok_bc and type(bc) == "number" and bc > 0 then return true, "battleCount" end
            local ok_sf, sf = pcall(g.get, center, "curSpecialFieldEntityId")
            if ok_sf and type(sf) == "number" and sf ~= 0 then return true, "specialField" end
            local ok_gc, gc = pcall(g.invoke, center, "get_inBattleGroupCount", CFG.none)
            if ok_gc and type(gc) == "number" and gc > 0 then return true, "battleGroup" end
            local ok_sw, sw = pcall(g.invoke, center, "get_isInSwtichBattle", CFG.none)
            if ok_sw and sw == true then return true, "switchBattle" end
            local ok_ex, ex = pcall(g.invoke, center, "get_isExitingBattle", CFG.none)
            if ok_ex and ex == true then return true, "exitingBattle" end
        end
        local ok_rg, graph = pcall(g.get, bm, "relationGraph")
        if ok_rg and graph then
            local ok_el, enemies = pcall(g.invoke, graph, "GetMyPlayerEnemyList", CFG.none)
            if ok_el and enemies then
                local ok_cnt, cnt = pcall(g.invoke, enemies, "get_Count", CFG.none)
                if ok_cnt and type(cnt) == "number" and cnt > 0 then return true, "enemyList" end
            end
        end
    end
    local ok_ui, ui_battle = pcall(g.invoke, scene.world, "get_UIBattleDataMgr", CFG.none)
    if ok_ui and ui_battle then
        local ok_md, mdict = pcall(g.get, ui_battle, "_monsterEntityDict")
        if ok_md and mdict then
            local ok_cnt, cnt = pcall(g.invoke, mdict, "get_Count", CFG.none)
            if ok_cnt and type(cnt) == "number" and cnt > 0 then return true, "uiBattle" end
        end
    end
    local ok_hud, hud = pcall(g.invoke, scene.world, "get_SpecialMonsterHudManager", CFG.none)
    if ok_hud and hud then
        local ok_t, tips = pcall(g.get, hud, "m_MainScreenTipsInBattle")
        if ok_t and tips == true then return true, "hudTips" end
    end
    local ok_pm, pm = pcall(g.invoke, scene.world, "get_playerMgr", CFG.none)
    local ok_pd, pd = ok_pm and pm and pcall(g.invoke, pm, "get_myPlayerData", CFG.none) or false, nil
    if ok_pd and pd then
        local ok_pe, player = pcall(g.invoke, pd, "get_playerEntity", CFG.none)
        if ok_pe and player then
            local ok_v, valid = pcall(g.invoke, player, "IsValid", CFG.none)
            if ok_v and valid == true then
                if bm then
                    local ok_ib, ib = pcall(g.invoke, bm, "IsInBattle", CFG.handle_arg, player)
                    if ok_ib and ib == true then return true, "playerInBattle" end
                end
                local ok_ent, ent = pcall(g.invoke, player, "get_entity", CFG.none)
                if ok_ent and ent then
                    local ok_d, data = pcall(g.get, ent, "data")
                    if ok_d and data then
                        local ok_st, st = pcall(g.invoke, data, "get_isInBattleSwtichState", CFG.none)
                        if ok_st and st == true then return true, "playerBattleState" end
                    end
                    local ok_sd, sdict = pcall(g.invoke, ent, "get_m_systemDict", CFG.none)
                    local bcs_cls = find_class(scene, "kibo_bcs_cls", "Lens.Gameplay.Modules.BigWorld", "BattleControlSystem")
                    local bcs_key = bcs_cls and g.reflection_type and g.reflection_type(bcs_cls) or nil
                    if ok_sd and sdict and bcs_key then
                        local ok_has, has = pcall(g.invoke, sdict, "ContainsKey", CFG.sys_type_arg, bcs_key)
                        if ok_has and has == true then
                            local ok_ctrl, ctrl = pcall(g.invoke, sdict, "get_Item", CFG.sys_type_arg, bcs_key)
                            if ok_ctrl and ctrl then
                                local ok_cb, cb = pcall(g.get, ctrl, "isInBattle")
                                if ok_cb and cb == true then return true, "battleControl" end
                            end
                        end
                    end
                end
            end
        end
        local ok_mc, main = pcall(g.invoke, pd, "GetPlayerMainControl", CFG.bool_arg, false)
        if ok_mc and main and bm then
            local ok_mv, mvalid = pcall(g.invoke, main, "IsValid", CFG.none)
            if ok_mv and mvalid == true then
                local ok_ib, ib = pcall(g.invoke, bm, "IsInBattle", CFG.handle_arg, main)
                if ok_ib and ib == true then return true, "mainInBattle" end
            end
        end
    end
    return false, nil
end

local diff_info_lua = [=[
local map_id = %d
if type(L_WorldMapLvStore) ~= "table" or not L_WorldMapLvStore.getNowLevel then return "" end
local ok_cur, cur = pcall(function() return L_WorldMapLvStore:getNowLevel(map_id) end)
cur = (ok_cur and tonumber(cur)) or 0
local ok_b, builder = pcall(function() return CS.Lens.Gameplay.UI.MapLvTabDataBuilder end)
if not ok_b or not builder then return "" end
local ok_t, tabs = pcall(function() return builder.FromWorldDifficultyCityTable(map_id, cur) end)
if not ok_t or not tabs then return "" end
local cnt = tonumber(tabs.Count) or 0
if cnt <= 0 then return "none" end
local max_lv = 0
for i = 0, cnt - 1 do
    local item = tabs[i]
    if item and item.isUnlocked == true then
        local lv = tonumber(item.difficultLv) or 0
        if lv > max_lv then max_lv = lv end
    end
end
if cur > max_lv then max_lv = cur end
return string.format("%%d|%%d", math.floor(cur), math.floor(max_lv))
]=]

function M.get_world_difficulty_info(scene, map_id)
    map_id = math.floor(tonumber(map_id) or 0)
    if map_id <= 0 then return nil end
    local ok, raw = pcall(run_game_lua, scene, diff_info_lua:format(map_id), "@KogyokuCapture/diff-info")
    if not ok or type(raw) ~= "string" or raw == "" or raw == "none" then return nil end
    local cur_s, max_s = raw:match("^(%d+)|(%d+)$")
    local cur_lv, max_lv = tonumber(cur_s) or 0, tonumber(max_s) or 0
    if cur_lv <= 0 or max_lv <= 0 then return nil end
    return { cur = cur_lv, max = max_lv }
end

local diff_req_lua = [=[
local key = %q
local map_id = %d
local target_lv = %d
if type(L_WorldMapLvStore) ~= "table" or not L_WorldMapLvStore.req_worldMapLevel then
    return "err:no_store"
end
local st = { done = false, err = -1, map_id = map_id, target = target_lv }
rawset(_G, key, st)
local ok_req, req_err = pcall(function()
    L_WorldMapLvStore:req_worldMapLevel(map_id, target_lv, function(rspData, errorCode)
        local succ = (L_Const and L_Const.errorCode and L_Const.errorCode.ErrCodeSucc) or 0
        local is_ok = (errorCode == nil) or (errorCode == 0) or (errorCode == succ)
        st.done = true
        st.err = is_ok and 0 or (tonumber(errorCode) or -1)
    end)
end)
if not ok_req then
    rawset(_G, key, nil)
    return "err:" .. tostring(req_err)
end
return "ok"
]=]

local diff_poll_lua = [=[
local key = %q
local map_id = %d
local target_lv = %d
if type(L_UI) == "table" and L_UI.close then
    for _, pname in ipairs({ "PageWorldLevelChange", "PageWorldMapLvDifficultyChange", "pageWorldLevelChange", "pageWorldMapLvDifficultyChange" }) do
        local ok_o, opened = pcall(function()
            return (L_UI.checkPageOpen and L_UI:checkPageOpen(pname)) or (L_UI.checkPageShown and L_UI:checkPageShown(pname))
        end)
        if ok_o and opened == true then
            pcall(function() L_UI:close(pname) end)
        end
    end
end
local cur = 0
if type(L_WorldMapLvStore) == "table" and L_WorldMapLvStore.getNowLevel then
    local ok_c, v = pcall(function() return L_WorldMapLvStore:getNowLevel(map_id) end)
    cur = (ok_c and tonumber(v)) or 0
end
local st = rawget(_G, key)
if st and st.done then
    if st.err ~= 0 then
        return string.format("error|%%d|%%d", math.floor(tonumber(st.err) or -1), math.floor(cur))
    end
    if cur == target_lv then
        return string.format("done|%%d", math.floor(cur))
    end
    return string.format("syncing|%%d", math.floor(cur))
end
if cur == target_lv then
    return string.format("done|%%d", math.floor(cur))
end
return string.format("pending|%%d", math.floor(cur))
]=]

function M.request_world_difficulty(scene, map_id, target_lv)
    map_id = math.floor(tonumber(map_id) or 0)
    target_lv = math.floor(tonumber(target_lv) or 0)
    if map_id <= 0 or target_lv <= 0 then return false, "bad_args" end
    local ok, res = pcall(run_game_lua, scene, diff_req_lua:format(CFG.diff_state_key, map_id, target_lv),
        "@KogyokuCapture/diff-req")
    if ok and res == "ok" then return true end
    return false, tostring(res or "lua_error")
end

function M.poll_world_difficulty(scene, map_id, target_lv)
    map_id = math.floor(tonumber(map_id) or 0)
    target_lv = math.floor(tonumber(target_lv) or 0)
    local ok, raw = pcall(run_game_lua, scene, diff_poll_lua:format(CFG.diff_state_key, map_id, target_lv),
        "@KogyokuCapture/diff-poll")
    if not ok or type(raw) ~= "string" then return "pending", 0 end
    local kind, a, b = raw:match("^([^|]+)|([^|]*)|?(.*)$")
    if kind == "done" then return "done", tonumber(a) or target_lv end
    if kind == "error" then return "error", tonumber(a) or -1, tonumber(b) or 0 end
    if kind == "syncing" then return "syncing", tonumber(a) or 0 end
    return "pending", tonumber(a) or 0
end

function M.clear_world_difficulty(scene)
    if not scene or not scene.g then return end
    pcall(run_game_lua, scene, clear_card_lua:format(CFG.diff_state_key), "@KogyokuCapture/diff-clear")
end

local transit_helper_lua = [=[
local function safe_num(v, d)
    local n = tonumber(v)
    if n == nil or n ~= n then return d or 0 end
    return n
end
local function find_birth(city_id, require_unlocked)
    local best_id = 0
    pcall(function()
        local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.MapMgr
        if not mgr then return end
        local store = mgr.mapStore
        local lists = {}
        local centers = { [100] = { 11, -44 }, [101] = { 600, 600 } }
        local center = centers[city_id]
        local best_dist = nil
        pcall(function() lists[#lists + 1] = mgr:GetAllTransferNode(city_id, true) end)
        pcall(function() lists[#lists + 1] = mgr:GetAllSubTransferNode(city_id, true) end)
        for _, list in ipairs(lists) do
            if list and type(list.Count) == "number" then
                for i = 0, list.Count - 1 do
                    local n = list[i]
                    if n and safe_num(n.sceneId, 0) == city_id and n.isUnLock then
                        local bid = math.floor(safe_num(n.birthPosId, 0))
                        local unlocked = bid > 0 and (not store or store:IsTransPointUnlock(bid))
                        if unlocked then
                            local d = 0
                            if center then
                                local ok_p, pos = pcall(function() return n:GetNodePos() end)
                                if ok_p and pos then
                                    d = (safe_num(pos.x, 0) - center[1]) ^ 2 + (safe_num(pos.z, 0) - center[2]) ^ 2
                                end
                            end
                            if not best_dist or d < best_dist then
                                best_id, best_dist = bid, d
                            end
                        end
                    end
                end
            end
        end
    end)
    if best_id > 0 then return best_id, true end
    if require_unlocked then return 0, false end
    local tbl = nil
    pcall(function() tbl = CS.Azur.Gameplay.Table.TDWorldBorthposTable end)
    if not tbl then return 0, false end
    local ok1, f1, p1 = pcall(function() return tbl.QueryCityBirthPos(city_id) end)
    if ok1 and f1 and safe_num(p1, 0) ~= 0 then return math.floor(safe_num(p1, 0)), false end
    local ok2, f2, p2 = pcall(function() return tbl.QueryCityBirthPos(city_id, 0) end)
    if ok2 and f2 and safe_num(p2, 0) ~= 0 then return math.floor(safe_num(p2, 0)), false end
    return 0, false
end
]=]

local pick_transit_lua = transit_helper_lua .. [=[
local origin = %d
if origin <= 0 or origin == 200 then return 0 end
if find_birth(origin, false) <= 0 then return 0 end
local cands = { 200, (origin == 100) and 101 or 100 }
for _, cid in ipairs(cands) do
    if cid ~= origin then
        local pt, unlocked = find_birth(cid, true)
        if pt > 0 and unlocked then return cid end
    end
end
for _, cid in ipairs(cands) do
    if cid ~= origin then
        local pt = find_birth(cid, false)
        if pt > 0 then return cid end
    end
end
return 0
]=]

local transfer_map_lua = transit_helper_lua .. [=[
local city_id = %d
if city_id <= 0 then return "err:bad_city" end
local ok, res = pcall(function()
    local proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter
    if not proxy then return "err:no_proxy" end
    local point = find_birth(city_id, false)
    if point <= 0 then return "err:no_birth" end
    local lt = nil
    pcall(function()
        local ET = CS.Azur.Gameplay.World.Proxy.ETranslateLoadingType
        if ET then
            local ok_c, v = pcall(function() return ET.__CastFrom(0) end)
            if ok_c and v ~= nil then
                lt = v
            else
                local ok_e, ve = pcall(function() return CS.System.Enum.ToObject(typeof(ET), 0) end)
                lt = (ok_e and ve ~= nil) and ve or (ET.None or ET.Normal or ET.Default)
            end
        end
    end)
    if lt == nil then lt = 0 end
    if pcall(function() proxy:RequestTransfer(city_id, point, lt) end) then return "ok" end
    if pcall(function() proxy:RequestTransfer(city_id, point, lt, false, false, 0, 0, nil) end) then return "ok" end
    if pcall(function() proxy:RequestTransfer(city_id, point) end) then return "ok" end
    return "err:invoke_failed"
end)
return ok and res or ("err:" .. tostring(res))
]=]

function M.pick_safe_transit_map(scene, origin_map_id)
    origin_map_id = math.floor(tonumber(origin_map_id) or 0)
    if origin_map_id <= 0 then return nil end
    local ok, cid = pcall(run_game_lua, scene, pick_transit_lua:format(origin_map_id), "@KogyokuCapture/pick-transit")
    cid = ok and math.floor(tonumber(cid) or 0) or 0
    return cid > 0 and cid or nil
end

local pick_revive_lua = transit_helper_lua .. [=[
local origin = %d
if origin <= 0 then return 0 end
local cands = { origin }
if origin ~= 200 then cands[#cands + 1] = 200 end
if origin == 100 then
    cands[#cands + 1] = 101
elseif origin == 101 then
    cands[#cands + 1] = 100
else
    cands[#cands + 1] = 100
    cands[#cands + 1] = 101
end
for _, cid in ipairs(cands) do
    local pt, unlocked = find_birth(cid, true)
    if pt > 0 and unlocked then return cid end
end
for _, cid in ipairs(cands) do
    local pt = find_birth(cid, false)
    if pt > 0 then return cid end
end
return 0
]=]

function M.pick_revive_map(scene, origin_map_id)
    origin_map_id = math.floor(tonumber(origin_map_id) or 0)
    if origin_map_id <= 0 then return nil end
    local ok, cid = pcall(run_game_lua, scene, pick_revive_lua:format(origin_map_id), "@KogyokuCapture/pick-revive")
    cid = ok and math.floor(tonumber(cid) or 0) or 0
    return cid > 0 and cid or nil
end

function M.transfer_map(scene, city_id)
    city_id = math.floor(tonumber(city_id) or 0)
    if city_id <= 0 then return false, "bad_city" end
    local ok, res = pcall(run_game_lua, scene, transfer_map_lua:format(city_id), "@KogyokuCapture/transfer-map")
    if ok and res == "ok" then return true end
    return false, tostring(res or "lua_error")
end

M.catch_reject_none = CFG.catch_reject_none
M.catch_reject_hp_above = CFG.catch_reject_hp_above
M.catch_reject_mythical_limit = CFG.catch_reject_mythical_limit

function M.ready(scene) return collect_actions.ready(scene) end
function M.swimming(scene) return collect_actions.swimming(scene) end
function M.airborne(scene) return collect_actions.airborne(scene) end
function M.recover_ground(scene, origin, search) return collect_actions.recover_ground(scene, origin, search) end
function M.preload_terrain(scene, target) return placement.preload_terrain(scene, target) end
function M.has_terrain_column(scene, target) return collect_actions.has_terrain_column(scene, target) end
function M.transfer_in_progress(scene)
    return world.transfer_in_progress and world.transfer_in_progress(scene) or false
end

local function make_transfer_callback(scene)
    return collect_actions.make_transfer_callback(scene, "@KogyokuCapture/kibo-transfer-completion")
end

function M.move_to(scene, target, standoff, use_teleport, search)
    local rings, reach
    if target.is_boss then
        -- Search the near shore first, retaining safe fallback rings for deep water.
        rings, reach = {3, 4.5, 6, 7.5, 10, 16, 24}, 40
    elseif standoff >= 7 then
        -- Normal Kibo: prefer 7m standoff, expand up to 34m to find dry shore for aquatic Kibos.
        rings, reach = {4.5, 12, 18, 26, 34}, 50
    elseif standoff >= 5 then
        -- Catchable special Kibo: prefer 6m, fallback up to 32m shore.
        rings, reach = {4, 10, 16, 24, 32}, 45
    else
        -- Close wake-up / Boss / unloaded sibling approach.
        rings, reach = {6, 3, 10, 16, 24}, 40
    end
    local info = {
        require_ground = true,
        range = reach,
        standoff = standoff,
        standoff_rings = rings,
        prefer_near = target.is_boss and M.boss_approach_range or nil,
        max_above = 15,
        max_below = 40
    }
    if search and search.closer_than then
        local limit_sq = search.closer_than ^ 2
        info.accept_position = function(x, y, z)
            return (x - target.x)^2 + (y - target.y)^2 + (z - target.z)^2 < limit_sq
        end
    end
    if use_teleport then
        if type(search) == "table" and not search.transfer_callback then
            search.transfer_callback = make_transfer_callback(scene)
        end
        return placement.teleport(scene, target, info, search)
    end
    return placement.move(scene, target, info, search)
end

return M
