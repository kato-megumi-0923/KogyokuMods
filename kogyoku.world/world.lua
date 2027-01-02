local targets = require("targets")
local egg_filter = require("egg_filter")
local stars = require("stars")
local exploration_points = require("exploration_points")
local playable_chests = require("playable_chests")
local object_cache = require("object_cache")
local M = {}
local none = {}
local int_arg = {"System.Int32"}
local two_ints = {"System.Int32", "System.Int32"}
local type_arg = {"System.Type"}
local array_args = {"System.Type", "System.Int32"}
local unit_array = {"Azur.Gameplay.Units.World.WorldUnit[]", "System.Int32"}
local server_array = {"Azur.Gameplay.World.Service.Map.ObjectServerData[]", "System.Int32"}
local interact_array = {"Azur.Gameplay.World.WorldInteract.WorldInteractObject[]", "System.Int32"}
local uint_arg = {"System.UInt32"}
local single3 = {"System.Single", "System.Single", "System.Single"}
local object_unknown, object_uncollected, object_collected = 0, 1, 2
local object_type_arg = {"Lens.Gameplay.Modules.Azur.EWorldObjectType"}
local resource_type, fixed_enemies_type = 12, 50
local star_object_type, wumi_object_type = 37, 163
local star_spawner_id, explore_spawner_type = 8001700, 30
local boss_exclude_height, boss_spawner_id = 5, 99013
local eep_process_idle = 0
local aoi_oor_direct_remove, aoi_oor_quality, aoi_oor_exclude, aoi_oor_disappear = 1, 2, 3, 4
local eep_process_loading, eep_process_filtering = 1, 2
local eep_process_running = 3
local eep_process_ended = 4
local egg_event_active, egg_reward_step = 0, 5
local egg_pair_range = 50
local nest_member_retry = 60
-- ETeleportGateGameState advances from Locked to PetPuzzle to Transport.
local gate_locked, gate_pet_puzzle = 0, 1
local camp_monster, camp_monster2 = 1, 7
local caught_special_hold = 600
local live_monster_limit = 64
local enemy_group_sync = "Azur.Gameplay.World.Service.Map.EnemyGroupSync"
local random_enemy_group_sync = "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
local world_enemy_group_class = "Azur.Gameplay.Units.World.WorldEnemyGroup"
local entity_handle_class = "Lens.Gameplay.Modules.BigWorld.EntityHandle"
-- Weekly Mythical Kibo map objects: 星云伊欧 in 新芽山谷, 绒心布里尼 in 弗利斯城邦.
local mythical_kibo_objects = {[100] = 200940, [101] = 200281}

function M.new(g)
    local world = assert(g.find("Lens.Gameplay.Modules.Azur", "AzurWorld"), "找不到大世界接口")
    local unit_type = assert(g.find("Azur.Gameplay.Units.World", "WorldUnit"), "找不到世界物件类型")
    return {
        world = world, g = g, array = g.find("System", "Array"), unit_type = g.reflection_type(unit_type),
        camera_manager = g.find("Lens.Framework.Managers", "CameraManager"),
        unity_camera = g.find("UnityEngine", "Camera"), units = {}, fixed_positions = {}, collected_nests = {},
        excluded_gathers = {}, unreachable_gathers = {}
    }
end

function M.new_collection(scene)
    return {
        g = scene.g, world = scene.world, array = scene.array, unit_type = scene.unit_type,
        map_id = scene.map_id, units = {}, fixed_positions = {}, collected_nests = scene.collected_nests,
        excluded_gathers = scene.excluded_gathers, unreachable_gathers = {},
        marker_scene = scene
    }
end

function M.map_id(s)
    local instance = s.g.invoke(s.world, "get_Instance", {})
    return instance and s.g.invoke(instance, "get_CurWorldId", {})
end

function M.map_unit(s, id)
    local g = s.g
    local manager = g.invoke(s.world, "get_WorldMapMgr", none)
    local units = manager and g.get(manager, "m_AllWorldMapUnits")
    -- Read the registry directly to avoid the generic GetWorldMapUnit overload.
    local unit = units and g.invoke(units, "ContainsKey", int_arg, id) and g.invoke(units, "get_Item", int_arg, id)
    return unit and not g.invoke(unit, "IsDispose", none) and unit or nil
end

function M.frame_expired(scene)
    return scene and scene.frame and scene.frame.expired()
end

function M.player(s)
    local g = s.g
    local pm = g.invoke(s.world, "get_playerMgr", {})
    local player = pm and g.invoke(pm, "get_myPlayerData", {})
    if player then
        return g.invoke(player, "get_mainControlPosition", {}), g.invoke(player, "get_isMountMainControl", {})
    end
end

function M.camera(s)
    local g = s.g
    local camera = g.invoke(s.camera_manager, "get_mainCamera", {})
    if not camera or not g.invoke(camera, "get_isActiveAndEnabled", {}) then
        camera = g.invoke(s.unity_camera, "get_main", {})
    end
    return camera
end

function M.view(s)
    return M.camera(s), M.player(s)
end

local function snapshot_values(s, dictionary, element, copy_args)
    local g = s.g
    local count = g.invoke(dictionary, "get_Count", none)
    local array = g.invoke(s.array, "CreateInstance", array_args, element, count)
    -- An enumerator would be invalidated by changes between scan frames.
    g.invoke(g.invoke(dictionary, "get_Values", none), "CopyTo", copy_args, array, 0)
    return array, count
end

function M.interactions(s)
    local g = s.g
    local manager = g.invoke(s.world, "get_InteractMgr", none)
    local objects = manager and g.get(manager, "m_AllWorldInteracts")
    if not objects then return end
    s.interact_type = s.interact_type
        or g.reflection_type(g.find("Azur.Gameplay.World.WorldInteract", "WorldInteractObject"))
    return manager, snapshot_values(s, objects, s.interact_type, interact_array)
end

local function egg_button_position(g, obj)
    -- CanTrigger also depends on range and facing, which must not gate the marker.
    if obj and g.invoke(obj, "GetConfigId", none) == 30
        and g.invoke(obj, "get_HasUIButton", none) and g.invoke(obj, "get_IsEnabled", none) then
        return g.invoke(obj, "GetWorldPosition", none)
    end
end

function M.nest_has_egg(s, nest)
    local _, array, count = M.interactions(s)
    local g = s.g
    for i = 0, (count or 0) - 1 do
        local pos = egg_button_position(g, g.invoke(array, "GetValue", int_arg, i))
        if pos and targets.distance(g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"), nest.x, nest.y, nest.z, 1) then
            return true
        end
    end
    return false
end

local function begin_special_records(s, scan)
    local g = s.g
    local server = g.get(scan.service, "m_Server")
    local records = server and g.get(server, "m_ObjectServerDatas")
    if not records then return end
    s.server_type = s.server_type or g.reflection_type(g.find("Azur.Gameplay.World.Service.Map", "ObjectServerData"))
    scan.special_records, scan.special_count = snapshot_values(s, records, s.server_type, server_array)
    scan.special_index = 0
end

local function gather_record_complete(g, service, id)
    local record = g.invoke(service, "GetServerData", int_arg, id)
    return record and g.get(record, "complete") == true
end

local function gather_available(g, service, id)
    return g.invoke(service, "IsObjectActive", int_arg, id) == true
        and g.invoke(service, "IsObjectComplete", int_arg, id) == false
end

local function gather_unit(s, id)
    local unit = M.map_unit(s, id)
    if unit and tostring(unit) == "Azur.Gameplay.Units.World.BreakableItem" then return unit end
end

local function break_component_broken(g, unit)
    local ok_bc, bc = pcall(g.get, unit, "m_BreakComponent")
    if not ok_bc or not bc then return false end
    local ok_hb, has_broken = pcall(g.get, bc, "m_HasBroken")
    if ok_hb and has_broken == true then return true end
    local ok_ib, is_breaked = pcall(g.get, bc, "m_isBreaked")
    if ok_ib and is_breaked == true then return true end
    local ok_rd, request_drop = pcall(g.get, bc, "m_isRequestDrop")
    if ok_rd and request_drop == true then return true end
    local ok_tb, trigger_break = pcall(g.invoke, unit, "IsTriggerBreak", none)
    return ok_tb and trigger_break == true
end

local function locally_state_complete(g, unit)
    return unit ~= nil and g.invoke(unit, "GetStateComplete", none) == true
end

local function locally_breaking(s, unit)
    if not unit then return false end
    local g = s.g
    if g.invoke(unit, "IsAlive", none) ~= false then return false end
    -- An unloaded or still-streaming BreakableItem also reports IsAlive()==false
    -- before its BreakItemComponent initializes, so require both a broken
    -- component and an active AOI entity.
    if not break_component_broken(g, unit) then return false end
    local container_id = g.get(unit, "m_DefaultAOIContainerId")
    if type(container_id) ~= "number" or container_id <= 0 then return false end
    local aoi = g.invoke(s.world, "get_AOI", none)
    if not aoi or g.invoke(aoi, "IsAOIPause", none) or g.get(aoi, "m_IsInLoading") then return false end
    local item = g.invoke(aoi, "GetAOIItem", int_arg, container_id)
    return item and g.get(item, "m_EntityCreated") == true and g.get(item, "m_IsInRange") == true
        and not g.get(item, "m_ExcludeFlag") and not g.get(item, "m_IsBlockByCond")
end

local function locally_collected(s, unit)
    if not unit then return false end
    return locally_state_complete(s.g, unit) or locally_breaking(s, unit)
end

local function gather_aoi_excluded(s, unit)
    if not unit then return false, false end
    local g = s.g
    local ok_sh, story_hidden = pcall(g.get, unit, "m_IsHideBreakItemByStory")
    if ok_sh and story_hidden == true then return true, true end
    local ok_gb, group_blocked = pcall(g.get, unit, "m_IsAOICreationBlockedByGroup")
    if ok_gb and group_blocked == true then return true, true end
    local ok_cid, container_id = pcall(g.get, unit, "m_DefaultAOIContainerId")
    if not ok_cid or type(container_id) ~= "number" then return false, false end
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    if not ok_aoi or not aoi or g.invoke(aoi, "IsAOIPause", none) or g.get(aoi, "m_IsInLoading") then
        return false, false
    end
    if container_id <= 0 then
        local ok_eid, eid = pcall(g.invoke, unit, "TryGetEntityId", none)
        local ok_wi, winst = pcall(g.invoke, unit, "get_WorldInstance", none)
        if ok_eid and (not eid or eid <= 0) and ok_wi and not winst then
            return true, false
        end
        return false, false
    end
    local ok_item, item = pcall(g.invoke, aoi, "GetAOIItem", int_arg, container_id)
    if not ok_item or not item then return false, false end
    if g.get(item, "m_ExcludeFlag") == true or g.get(item, "m_IsBlockByCond") == true then
        return true, true
    end
    local ok_oor, oor = pcall(g.get, item, "m_OutOfRangeReason")
    if ok_oor and (oor == aoi_oor_exclude or oor == aoi_oor_disappear) then return true, true end
    local ok_ext, ex_type = pcall(g.invoke, item, "get_excludeType", none)
    if ok_ext and type(ex_type) == "number" and ex_type > 0 then return true, true end
    local ok_fit, appear_fit = pcall(g.invoke, item, "IsAppearCondFit", none)
    if ok_fit and appear_fit == false then return true, false end
    if ok_oor and oor == aoi_oor_direct_remove then return true, false end
    if ok_oor and oor == aoi_oor_quality then
        local ok_d, d2d = pcall(g.get, item, "m_Dist2D")
        if ok_d and type(d2d) == "number" and d2d <= 15 then return true, false end
    end
    return false, false
end

local function world_map_missing_or_filtered(s, id)
    if not id then return false end
    local g = s.g
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    if ok_aoi and aoi then
        local ok_p, paused = pcall(g.invoke, aoi, "IsAOIPause", none)
        local ok_il, in_loading = pcall(g.get, aoi, "m_IsInLoading")
        if (ok_p and paused == true) or (ok_il and in_loading == true) then return false end
    end
    local ok_m, manager = pcall(g.invoke, s.world, "get_WorldMapMgr", none)
    if not ok_m or not manager then return false end
    local ok_f, filtered = pcall(g.get, manager, "m_FilteredOutIds")
    if ok_f and filtered then
        local ok_fc, is_filtered = pcall(g.invoke, filtered, "Contains", int_arg, id)
        if ok_fc and is_filtered == true then return true end
    end
    local ok_u, units = pcall(g.get, manager, "m_AllWorldMapUnits")
    local ok_bd, brief_dict = pcall(g.get, manager, "m_WorldMapId2BriefIdDict")
    local u_cnt = ok_u and units and select(2, pcall(g.invoke, units, "get_Count", none))
    local b_cnt = ok_bd and brief_dict and select(2, pcall(g.invoke, brief_dict, "get_Count", none))
    if (type(u_cnt) == "number" and u_cnt > 0) or (type(b_cnt) == "number" and b_cnt > 0) then
        local ok_ex, exists = pcall(g.invoke, manager, "IsWorldMapExist", int_arg, id)
        if ok_ex and exists == false then return true end
    end
    return false
end

local function read_exclude_ranges(s)
    local ranges = {}
    local g = s.g
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    if not ok_aoi or not aoi then return ranges end
    local ok_qt, qt = pcall(g.get, aoi, "m_AOIQuadTree")
    if not ok_qt or not qt then return ranges end
    local ok_dict, dict = pcall(g.get, qt, "m_ExcludeRangeDict")
    if not ok_dict or not dict then return ranges end
    local ok_keys, keys = pcall(g.invoke, dict, "get_Keys", none)
    if not ok_keys or not keys then return ranges end
    local ok_en, en = pcall(g.invoke, keys, "GetEnumerator", none)
    if not ok_en or not en then return ranges end
    while true do
        local ok_next, has_next = pcall(g.invoke, en, "MoveNext", none)
        if not ok_next or has_next ~= true then break end
        local ok_k, key = pcall(g.invoke, en, "get_Current", none)
        local ok_v, entry
        if ok_k and key ~= nil then
            ok_v, entry = pcall(g.invoke, dict, "get_Item", int_arg, key)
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

local function point_in_exclude_range(s, x, y, z)
    local ranges = s.exclude_ranges
    if not ranges then
        ranges = read_exclude_ranges(s)
        s.exclude_ranges = ranges
    end
    for i = 1, #ranges do
        local r = ranges[i]
        local dx, dz = x - r.cx, z - r.cz
        if dx * dx + dz * dz <= r.r2 and math.abs(y - r.cy) <= r.height then
            return true
        end
    end
    return false
end

local function unreachable_set(s)
    -- 落点失败仅限本轮跳过，不再持久化到磁盘以免误杀永久漏点
    return s and s.unreachable_gathers or nil
end

local function gather_excluded_unit(s, id, unit)
    local unreachable = unreachable_set(s)
    if unreachable ~= nil and id ~= nil and unreachable[id] == true then return true end
    local cache = s.excluded_gathers
    if unit and s.g.invoke(unit, "IsAlive", none) == true then
        if cache and id then cache[id] = nil end
        return false
    end
    local aoi_excluded, cacheable = gather_aoi_excluded(s, unit)
    if aoi_excluded then
        if cacheable and cache and id then cache[id] = true end
        return true
    end
    if not unit and world_map_missing_or_filtered(s, id) then
        return true
    end
    if cache ~= nil and id ~= nil and cache[id] == true then return true end
    local target = id and ((s.units and s.units[id]) or (s.gather_points and s.gather_points[id]))
    if target and type(target.x) == "number" and point_in_exclude_range(s, target.x, target.y, target.z) then
        return true
    end
    return false
end

local function aoi_loader_busy(g, aoi, cid)
    local ok_l, loader = pcall(g.get, aoi, "m_AoiLoader")
    if ok_l and loader then
        local ok_ts, id_set = pcall(g.get, loader, "m_TempCommandIDSet")
        if ok_ts and id_set and cid then
            local ok_c, has = pcall(g.invoke, id_set, "Contains", int_arg, cid)
            if ok_c and has == true then return true end
        end
        local ok_q, queue = pcall(g.get, loader, "m_CommandQueue")
        if ok_q and queue then
            local ok_qc, cnt = pcall(g.invoke, queue, "get_Count", none)
            if ok_qc and type(cnt) == "number" and cnt > 0 then return true end
        end
    end
    local ok_p, pending = pcall(g.get, aoi, "m_PendingCreateWorldObjs")
    if ok_p and pending then
        local ok_pc, cnt = pcall(g.invoke, pending, "get_Count", none)
        if ok_pc and type(cnt) == "number" and cnt > 0 then return true end
    end
    local ok_f, inflight = pcall(g.get, aoi, "m_InFlightCreateWorldObjs")
    if ok_f and inflight then
        local ok_fc, cnt = pcall(g.invoke, inflight, "get_Count", none)
        if ok_fc and type(cnt) == "number" and cnt > 0 then return true end
    end
    return false
end

function M.gather_load_state(s, id, unit)
    local g = s.g
    unit = unit or (id and gather_unit(s, id))
    if gather_excluded_unit(s, id, unit) then return "excluded" end
    if not unit then
        local ok_m, manager = pcall(g.invoke, s.world, "get_WorldMapMgr", none)
        if ok_m and manager then
            local ok_bd, brief_dict = pcall(g.get, manager, "m_WorldMapId2BriefIdDict")
            if ok_bd and brief_dict then
                local ok_hb, has_brief = pcall(g.invoke, brief_dict, "ContainsKey", int_arg, id)
                if ok_hb and has_brief == true then return "loading" end
            end
        end
        return "unknown"
    end
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    local aoi_item, cid
    local missing_aoi_container = false
    if ok_aoi and aoi then
        local ok_p, paused = pcall(g.invoke, aoi, "IsAOIPause", none)
        local ok_il, in_loading = pcall(g.get, aoi, "m_IsInLoading")
        if (ok_p and paused == true) or (ok_il and in_loading == true) then return "loading" end
        local ok_cid, container_id = pcall(g.get, unit, "m_DefaultAOIContainerId")
        if ok_cid and type(container_id) == "number" then
            if container_id > 0 then
                cid = container_id
                local ok_it, item = pcall(g.invoke, aoi, "GetAOIItem", int_arg, cid)
                if ok_it and item then aoi_item = item end
            else
                missing_aoi_container = true
            end
        end
    end
    if aoi_item then
        local ok_ir, in_range = pcall(g.get, aoi_item, "m_IsInRange")
        if ok_ir and in_range == false then
            local ok_d, d2d = pcall(g.get, aoi_item, "m_Dist2D")
            if ok_d and type(d2d) == "number" and d2d <= 15 and not aoi_loader_busy(g, aoi, cid) then
                return "not_loading"
            end
            return "loading"
        end
        local ok_ec, ent_created = pcall(g.get, aoi_item, "m_EntityCreated")
        local ok_wec, went_created = pcall(g.get, aoi_item, "m_WorldEntityCreated")
        if (ok_ec and ent_created == false) or (ok_wec and went_created == false) then
            return "loading"
        end
    end
    local ok_wi, winst = pcall(g.invoke, unit, "get_WorldInstance", none)
    if not ok_wi then return "unknown" end
    if not winst then
        if missing_aoi_container then
            local ok_eid, eid = pcall(g.invoke, unit, "TryGetEntityId", none)
            if ok_eid and (not eid or eid <= 0) then return "not_loading" end
        end
        return "loading"
    end
    local ok_ff, fail_flag = pcall(g.get, winst, "m_CreateFailFlag")
    if ok_ff and fail_flag == true then return "failed" end
    local ok_r, is_ready = pcall(g.invoke, winst, "get_isReady", none)
    if ok_r and is_ready == false then return "loading" end
    local ok_m, model = pcall(g.get, winst, "m_model")
    if ok_m and model == nil then return "loading" end
    local ok_wic, wic = pcall(g.get, winst, "m_WorldItemController")
    if ok_wic and wic then
        local ok_dl, dyn = pcall(g.get, wic, "m_DynamicLoadModelIdList")
        if ok_dl and dyn then
            local ok_dc, dcnt = pcall(g.invoke, dyn, "get_Count", none)
            if ok_dc and type(dcnt) == "number" and dcnt > 0 then return "loading" end
        end
    end
    if tostring(unit) == "Azur.Gameplay.Units.World.BreakableItem" then
        local ok_bc, bc = pcall(g.get, unit, "m_BreakComponent")
        if not ok_bc or not bc then return "loading" end
        local ok_fhp, full_hp = pcall(g.invoke, unit, "GetFullHp", none)
        if ok_fhp and type(full_hp) == "number" and full_hp <= 0 then return "loading" end
    end
    if ok_r and is_ready == true then return "ready" end
    return "unknown"
end

-- 判断目标点是否处于“AOI 已完全空闲但目标实体/模型仍不存在”状态（常见于任务/时段/天气未激活的幽灵点），
-- 供 auto_collect 落地观察短暂时间后快速熔断跳过，避免每个幽灵点白白卡满 3.5~6s。
function M.gather_aoi_idle_missing(s, id)
    if not s or not s.g or not s.world or not id then return false end
    local g = s.g
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    if not ok_aoi or not aoi then return false end
    local ok_p, paused = pcall(g.invoke, aoi, "IsAOIPause", none)
    local ok_il, in_loading = pcall(g.get, aoi, "m_IsInLoading")
    if (ok_p and paused == true) or (ok_il and in_loading == true) then return false end
    local unit = gather_unit(s, id)
    local cid = nil
    if unit then
        local ok_cid, container_id = pcall(g.get, unit, "m_DefaultAOIContainerId")
        if ok_cid and type(container_id) == "number" and container_id > 0 then
            cid = container_id
        end
    end
    if aoi_loader_busy(g, aoi, cid) then return false end
    if not unit then return true end
    local ok_wi, winst = pcall(g.invoke, unit, "get_WorldInstance", none)
    if not ok_wi then return false end
    if not winst then return true end
    local ok_r, is_ready = pcall(g.invoke, winst, "get_isReady", none)
    if ok_r and is_ready == true then return false end
    local ok_m, model = pcall(g.get, winst, "m_model")
    if ok_m and model ~= nil then return false end
    local ok_wic, wic = pcall(g.get, winst, "m_WorldItemController")
    if ok_wic and wic then
        local ok_dl, dyn = pcall(g.get, wic, "m_DynamicLoadModelIdList")
        if ok_dl and dyn then
            local ok_dc, dcnt = pcall(g.invoke, dyn, "get_Count", none)
            if ok_dc and type(dcnt) == "number" and dcnt > 0 then return false end
        end
    end
    return true
end

-- During TransferSceneTask the main page can remain visible and AOI can
-- already be unpaused. Conversely, callbacks can survive an interrupted flow.
local flow_api, flow_class
function M.game_loading(g)
    if flow_api ~= g then
        local ok, cls = pcall(g.find, "Azur.Gameplay.Flows", "GameFlow")
        flow_api, flow_class = g, ok and cls or nil
    end
    if not flow_class then return end
    local ok, loading = pcall(g.invoke, flow_class, "get_inLoading", none)
    if ok and type(loading) == "boolean" then return loading, flow_class end
end

-- Only a synchronous, mod-started SameSceneTransfer can be associated with
-- this landing. Keep its identity separate from the worker discarded by Stop.
function M.track_transfer(s, position)
    local root, g = s.marker_scene or s, s.g
    root.own_transfer = nil
    local loading, flow = M.game_loading(g)
    if not loading or g.invoke(flow, "get_CurRunningFlow", none) ~= 4 then return end
    local id = g.get(flow, "_runningCoroutineId")
    if type(id) == "number" and id > 0 then
        root.own_transfer = {id = id, map = s.map_id, position = position}
    end
end

-- A normal stop leaves the game's transfer alone. Only a confirmed stall
-- in the original scene-loading task qualifies for a single cancellation.
function M.cancel_stalled_transfer(s, flow, dt)
    local transfer = s.own_transfer
    if not transfer or not transfer.stopped then return end
    transfer.poll_in = (transfer.poll_in or 0) - dt
    if transfer.poll_in > 0 then return end
    transfer.poll_in = 1
    local g = s.g
    if g.get(flow, "_runningCoroutineId") ~= transfer.id
        or g.invoke(flow, "get_CurRunningFlow", none) ~= 4
        or M.map_id(s) ~= transfer.map or g.invoke(flow, "HasDeferredFlow", none) ~= false then
        s.own_transfer = nil
        return
    end
    local current = g.invoke(flow, "get_CurrentFlow", none)
    if not current or g.invoke(current, "get_DiagnosticStalledSeconds", none) < 60 then return end
    local task = g.invoke(current, "get_CurTask", none)
    if tostring(task) ~= "Azur.Gameplay.Flows.TransferSceneTask"
        or g.invoke(task, "IsTaskComplete", none) ~= false then return end
    local tr = g.get(task, "m_Transform")
    local pos = tr and g.invoke(tr, "get_position", none)
    local dest = transfer.position
    if not pos or not targets.distance(g.get(pos,"x"), g.get(pos,"y"), g.get(pos,"z"),
        dest.x, dest.y, dest.z, 0.5) then return end
    s.own_transfer = nil
    g.invoke(flow, "InterruptCurrentFlow", none)
    return true
end

function M.transfer_in_progress(s)
    local g = s.g
    local ok_aoi, aoi = pcall(g.invoke, s.world, "get_AOI", none)
    if ok_aoi and aoi then
        local ok_p, paused = pcall(g.invoke, aoi, "IsAOIPause", none)
        local ok_il, in_loading = pcall(g.get, aoi, "m_IsInLoading")
        if (ok_p and paused == true) or (ok_il and in_loading == true) then return true end
    end
    local loading = M.game_loading(g)
    if loading ~= nil then return loading end
    local ok_pm, posmgr = pcall(g.invoke, s.world, "get_positionMgr", none)
    if not ok_pm or not posmgr then return nil end
    local ok_ctrl, ctrl = pcall(g.get, posmgr, "m_Controller")
    if not ok_ctrl or not ctrl then return nil end
    local ok_tr, transfer = pcall(g.get, ctrl, "<Transfer>k__BackingField")
    if not ok_tr or not transfer then return nil end
    local ok_cbs, cbs = pcall(g.get, transfer, "m_TransferCallbacks")
    if not ok_cbs or not cbs then return nil end
    local ok_cnt, cnt = pcall(g.invoke, cbs, "get_Count", none)
    if ok_cnt and type(cnt) == "number" then return cnt > 0 end
    return nil
end

function M.note_unreachable_gather(s, id)
    if not s or not id then return end
    s.unreachable_gathers = s.unreachable_gathers or {}
    s.unreachable_gathers[id] = true
    if s.units then s.units[id] = nil end
    if s.gather_points then s.gather_points[id] = nil end
end

function M.clear_unreachable_gather(s, id)
    if s and s.unreachable_gathers and id then s.unreachable_gathers[id] = nil end
end

local spawner_reborn_cache = {}
local GATHER_TIMEOUT_COOLDOWN_SEC = 1800 -- 模型加载超时/无法采集：30 分钟短冷却

local function read_spawner_reborn(s, spawner_id)
    if type(spawner_id) ~= "number" or spawner_id <= 0 then return "daily" end
    local cached = spawner_reborn_cache[spawner_id]
    if cached ~= nil then return cached end
    local mode = "daily"
    pcall(function()
        local g = s and s.g
        if not g then return end
        s.spawner_table = s.spawner_table or g.find("Azur.Gameplay.Table", "TDWorldSpawnerTable")
        if not s.spawner_table then return end
        local row = g.invoke(s.spawner_table, "GetData", int_arg, spawner_id)
        if not row then return end
        local raw = nil
        local ok_g, val = pcall(g.invoke, row, "get_spawnerReborn", none)
        if ok_g and type(val) == "string" then
            raw = val
        else
            local ok_f, fv = pcall(g.get, row, "spawnerReborn")
            if ok_f and type(fv) == "string" then raw = fv end
        end
        if type(raw) == "string" and raw ~= "" then
            local sec = tonumber(raw:match("^1|(%d+)$"))
            if sec and sec >= 60 then
                mode = math.min(sec, 86400 * 7)
            end
        end
    end)
    spawner_reborn_cache[spawner_id] = mode
    return mode
end

local function gather_cooldown_cache(s)
    if not s then return nil end
    local ok, cache = pcall(object_cache.open_gather_cooldown, s)
    if ok and cache then
        s.gather_cooldown_cache = cache
        return cache
    end
    return s.gather_cooldown_cache
end

function M.note_gather_collected(s, id, spawner_id)
    if not s or type(id) ~= "number" then return false end
    local cache = gather_cooldown_cache(s)
    if not cache then return false end
    local now_unix = object_cache.unix_now(s)
    if now_unix <= 0 then return false end
    local sp = spawner_id
    if (not sp or sp <= 0) and s.units and s.units[id] then
        sp = s.units[id].spawner_id
    end
    if (not sp or sp <= 0) and s.gather_points and s.gather_points[id] then
        sp = s.gather_points[id].spawner_id
    end
    local rule = read_spawner_reborn(s, sp)
    local expire = type(rule) == "number" and (now_unix + rule) or object_cache.next_daily_reset(now_unix)
    local ok, saved = pcall(object_cache.remember_gather_cooldown, cache, id, expire, now_unix, false)
    return ok and saved == true
end

function M.note_gather_timeout(s, id, ttl_sec)
    if not s or type(id) ~= "number" then return false end
    local cache = gather_cooldown_cache(s)
    if not cache then return false end
    local now_unix = object_cache.unix_now(s)
    if now_unix <= 0 then return false end
    local ttl = (type(ttl_sec) == "number" and ttl_sec > 0) and ttl_sec or GATHER_TIMEOUT_COOLDOWN_SEC
    local ok, saved = pcall(object_cache.remember_gather_cooldown, cache, id, now_unix + ttl, now_unix, false)
    return ok and saved == true
end

function M.is_gather_cooled(s, id)
    if not s or type(id) ~= "number" then return false end
    local cache = gather_cooldown_cache(s)
    if not cache then return false end
    -- 活物优先纠偏：若该点在当前 AOI 内确认活着且未采，自动忽略并清理旧冷却记录。
    local unit = gather_unit(s, id)
    if unit then
        local ok_a, alive = pcall(s.g.invoke, unit, "IsAlive", none)
        if ok_a and alive == true and not locally_collected(s, unit) then
            pcall(object_cache.forget_gather_cooldown, cache, id)
            return false
        end
    end
    local now_unix = object_cache.unix_now(s)
    local ok, cooled = pcall(object_cache.is_gather_cooled, cache, id, now_unix)
    return ok and cooled == true
end

function M.flush_gather_cooldown(s)
    if not s then return false end
    local cache = s.gather_cooldown_cache or gather_cooldown_cache(s)
    if not cache then return false end
    local now_unix = object_cache.unix_now(s)
    local ok, saved = pcall(object_cache.flush_gather_cooldown, cache, now_unix)
    return ok and saved == true
end

function M.clear_gather_cooldown(s)
    if not s then return 0, 0 end
    local ok, entries, files = pcall(object_cache.clear_gather_cooldown, s)
    s.gather_points = nil
    s.scan = nil
    if s.collection then
        s.collection.gather_points = nil
        s.collection.scan = nil
    end
    if ok then return entries or 0, files or 0 end
    return 0, 0
end

function M.gather_excluded(s, id)
    return gather_excluded_unit(s, id, gather_unit(s, id))
end

function M.gather_available(s, id)
    local g = s.g
    local service = g.get(g.invoke(s.world, "get_service", none), "map")
    local unit = service and gather_unit(s, id)
    return service and gather_available(g, service, id) and not gather_record_complete(g, service, id)
        and not locally_collected(s, unit) and not gather_excluded_unit(s, id, unit)
end

function M.gather_breaking(s, id)
    return locally_breaking(s, gather_unit(s, id))
end

function M.gather_complete(s, id)
    local g = s.g
    local service = g.get(g.invoke(s.world, "get_service", none), "map")
    -- Require server-synced completion before confirming pickup and moving/teleporting
    -- out of AOI. Local m_HasBroken/m_isBreaked flags flip immediately at t=0 before
    -- BreakItemComponent.BreakItemRunning waits dropTime to send the drop RPC; leaving
    -- AOI before server completion disposes the component and loses the drop.
    return (service and (g.invoke(service, "IsObjectComplete", int_arg, id) == true
        or gather_record_complete(g, service, id)))
        or locally_state_complete(g, gather_unit(s, id))
end

function M.gather_retryable(s, id)
    local g = s.g
    local unit = gather_unit(s, id)
    local entity_id = unit and g.invoke(unit, "TryGetEntityId", none)
    -- Unloaded registry entries and unknown server state cannot confirm a missed pickup.
    if not (entity_id and entity_id > 0) then return false end
    if g.invoke(unit, "IsAlive", none) == true then return M.gather_available(s, id) end
    -- A loaded 0/N HP unbroken BreakableItem can still be rescued via OnEntityTakenDamage.
    local ok_bc, bc = pcall(g.get, unit, "m_BreakComponent")
    if not ok_bc or not bc or break_component_broken(g, unit) then return false end
    local ok_fhp, full_hp = pcall(g.invoke, unit, "GetFullHp", none)
    return ok_fhp and type(full_hp) == "number" and full_hp > 0 and M.gather_available(s, id)
end

function M.tracked_gather_spawners(s)
    local g = s.g
    local map = g.invoke(s.world, "get_MapMgr", none)
    local store = map and g.invoke(map, "GetMapStore", none)
    local id = store and g.invoke(store, "GetCurTraceCollectionId", none)
    if not id or id <= 0 then
        s.gather_trace_id, s.gather_trace_spawners = nil, nil
        return
    end
    if id ~= s.gather_trace_id then
        local config = g.find("Azur.Gameplay.Table", "TDWorldCollectingTable")
        local row = config and g.invoke(config, "GetData", int_arg, id)
        local list = row and g.invoke(row, "get_spawnerId", none)
        local spawners = {}
        for i = 0, (list and g.invoke(list, "get_Count", none) or 0) - 1 do
            local spawner_id = g.invoke(list, "get_Item", int_arg, i)
            if spawner_id then spawners[spawner_id] = true end
        end
        s.gather_trace_id, s.gather_trace_spawners = id, spawners
    end
    return s.gather_trace_spawners
end

function M.begin_scan(s, enabled)
    local g = s.g
    local manager = g.invoke(s.world, "get_WorldMapMgr", {})
    if not manager then return false end
    local service = g.get(g.invoke(s.world, "get_service", {}), "map")
    if enabled.gather then
        if not service or g.get(service, "m_ScenePrepared") ~= true then return false end
        local scan = {gather = true, service = service, matches = s.gather_points or {}, index = 0, count = 0}
        if not s.gather_points then
            s.exclude_ranges = read_exclude_ranges(s)
            local ok_b, boss_ids = pcall(g.invoke, service, "GetObjectsIdByType", object_type_arg, fixed_enemies_type)
            if ok_b and boss_ids then
                local ok_bc, boss_count = pcall(g.invoke, boss_ids, "get_Count", none)
                if ok_bc and type(boss_count) == "number" and boss_count > 0 then
                    scan.boss_ids, scan.boss_index, scan.boss_count = boss_ids, 0, boss_count
                end
            end
            scan.ids = g.invoke(service, "GetObjectsIdByType", object_type_arg, resource_type)
            scan.count = scan.ids and g.invoke(scan.ids, "get_Count", none) or 0
        end
        s.scan = scan
        return true
    end
    local scan = {i = 0, count = 0, j = 0, num_ids = 0, matches = {}, service = service, listed = {},
                  unknown = {}, groups = {}, group_index = 1, point_index = 1, nests = {}, nest_eggs = {}}
    if not s.marker_scene then s.special_kibo_enabled = enabled.special_kibo == true end
    if enabled.special_kibo and g.get(service, "m_ScenePrepared") == true then
        scan.special_kibo = true
        scan.special_records_pending = true
    end
    if (enabled.star or enabled.puzzle or enabled.wumi or enabled.repair) and g.get(service, "m_ScenePrepared") == true then
        scan.cache = object_cache.open(s)
        if scan.cache then scan.known = {} end
    end
    local exploration = exploration_points[s.map_id]
    local scan_collectibles = enabled.chest or enabled.egg or enabled.star
        or (enabled.egg_nest and exploration and exploration.egg_nest)
    scan.egg = enabled.egg
    -- Keep known stars in the display snapshot for quick visibility toggles,
    -- and always enable star scanning when the collector explicitly requests stars.
    scan.star = enabled.star == true or not s.marker_scene
    if scan_collectibles and scan.star and stars[s.map_id] then
        scan.groups[1] = {kind = "star", points = stars[s.map_id]}
    end
    if (enabled.star or enabled.wumi) and g.get(service, "m_ScenePrepared") == true then
        local dyn_types = {}
        local function add_dyn_type(kind, obj_type)
            local ok_ids, ids = pcall(g.invoke, service, "GetObjectsIdByType", object_type_arg, obj_type)
            if ok_ids and ids then
                local ok_cnt, cnt = pcall(g.invoke, ids, "get_Count", none)
                if ok_cnt and type(cnt) == "number" and cnt > 0 then
                    dyn_types[#dyn_types + 1] = {kind = kind, ids = ids, count = cnt}
                end
            end
        end
        if enabled.star then add_dyn_type("star", star_object_type) end
        if enabled.wumi then add_dyn_type("wumi", wumi_object_type) end
        if #dyn_types > 0 then
            scan.dynamic_explore_types = dyn_types
            scan.dyn_type_index = 1
            scan.dyn_item_index = 0
        end
    end
    if exploration then
        if enabled.egg and exploration.egg then
            scan.groups[#scan.groups + 1] = {kind = "egg", points = exploration.egg}
        end
        if enabled.egg or enabled.egg_nest then scan.egg_nests = exploration.egg_nest end
        if enabled.egg_nest and scan.egg_nests then scan.nest_reasons = {} end
        for _, kind in ipairs(targets.exploration_kinds) do
            if exploration[kind] and enabled[kind]
                and (kind ~= "repair" or g.get(service, "m_ScenePrepared") == true) then
                scan.groups[#scan.groups + 1] = {kind = kind, points = exploration[kind]}
            end
        end
        if enabled.challenge or enabled.photo or enabled.portal then
            local playables = g.invoke(s.world, "get_PlayableUnitMgr", {})
            local store = playables and g.invoke(playables, "get_store", {})
            if store and g.invoke(store, "get_IsInitialized", {}) then
                scan.playable_store, scan.playable_manager = store, playables
            end
        end
    end
    local scan_world_objects = scan_collectibles or enabled.mimic
    if scan_world_objects or scan.special_kibo then
        -- GetDynamicObjects and GetDynamicData read the current map's local cache.
        scan.ids = g.invoke(g.invoke(service, "GetDynamicObjects", {}), "ToArray", {})
        scan.num_ids = g.invoke(scan.ids, "get_Length", {})
    end
    if scan_world_objects then
        local units = g.get(manager, "m_AllWorldMapUnits")
        scan.unit_dict = units
        scan.array, scan.count = snapshot_values(s, units, s.unit_type, unit_array)
    end
    scan.world_objects, scan.mimic = scan_world_objects, enabled.mimic
    if enabled.chest then
        local ok, playables = pcall(playable_chests.begin, s, service)
        if ok then scan.playables = playables end
    end
    s.scan = scan
    return true
end

local function object_state(g, service, id, kind)
    local state = g.invoke(service, "GetObjectCompleteState", int_arg, id)
    -- The collection worker can already have a positive confirmation while the
    -- display cache still says uncollected. Recheck only actual pickup candidates.
    if state == object_uncollected and (kind == "chest" or kind == "mimic" or kind == "egg" or kind == "star" or kind == "wumi") then
        local ok, done = pcall(g.invoke, service, "IsObjectComplete", int_arg, id)
        if ok and done == true then return object_collected end
    end
    return state
end

local function show_map_object(g, scan, id, kind)
    local state = object_state(g, scan.service, id, kind)
    -- Fixed eggs respawn, so completion from a past visit cannot suppress their sync.
    local cache = kind ~= "egg" and scan.cache
    if cache and (state == object_uncollected or state == object_collected) then
        scan.known[id] = state
    end
    -- Old completion can suppress redundant queries. Old incompletion cannot make a marker visible.
    local cached_complete = cache and cache.states[id] == object_collected
    scan.unknown[id] = state == object_unknown and not cached_complete and kind or nil
    local show = state == object_uncollected
    if not show then scan.matches[id] = nil end
    return show
end

local function show_live_object(g, scan, id, kind)
    if kind == "star" then
        return show_map_object(g, scan, id, kind)
    end
    return object_state(g, scan.service, id, kind) == object_uncollected
end

local function remember(g, scan, id, kind, chest_type, pos, unit, spawner_id)
    -- Playable chests without a world-map ID are handled by their parent and child IDs.
    if not pos or (id == 0 and (kind == "chest" or kind == "mimic")) then return end
    if (kind == "mimic" and not scan.mimic) or (kind == "star" and not scan.star) then return end
    if show_live_object(g, scan, id, kind) then
        local x, y, z = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
        scan.matches[id] = {kind = kind, chest_type = chest_type, spawner_id = spawner_id, pos = pos, x = x, y = y, z = z, unit = unit}
        if kind == "egg" and scan.egg_nests then
            -- The egg and the nest can have different IDs and slightly different positions.
            for _, point in ipairs(scan.egg_nests) do
                local nest_id, nx, ny, nz, event_id = table.unpack(point)
                if nest_id ~= id and targets.distance(x, y, z, nx, ny, nz, 1) then
                    scan.nest_eggs[nest_id] = id
                    scan.matches[id].nest_id, scan.matches[id].nest_event_id = nest_id, event_id
                    if scan.nests[nest_id] then
                        scan.nests[nest_id], scan.matches[nest_id] = nil, nil
                    end
                end
            end
        end
        return true
    end
end

function M.nest_reward_state(s, event_id)
    if not event_id then return false, false end
    local g = s.g
    if not s.eep_store then
        local manager = g.find("Lens.Gameplay.UI", "StoreManager")
        local store_class = g.find("Azur.Gameplay.EEP", "EEPStore")
        local instance = manager and g.invoke(manager, "get_isInstanced", none)
            and g.invoke(manager, "get_Instance", none)
        local stores = instance and g.get(instance, "m_typeDict")
        local store_type = store_class and g.reflection_type(store_class)
        if stores and store_type and g.invoke(stores, "ContainsKey", type_arg, store_type) then
            s.eep_store = g.invoke(stores, "get_Item", type_arg, store_type)
        end
    end
    local store = s.eep_store
    if not store or not g.invoke(store, "get_IsInitialized", none) then return false, false end
    local event = g.invoke(store, "GetEventData", int_arg, event_id)
    local confirming = g.invoke(store, "IsRewardConfirming", uint_arg, event_id) == true
    -- Step 5 enters the reward stage and can still have a live pickup.
    local status = event and g.get(event, "status")
    return type(status) == "number" and status ~= egg_event_active, confirming, event
end

local function fixed_object_row(s, id)
    local g = s.g
    s.worldmap_table = s.worldmap_table or g.find("Azur.Gameplay.Table", "TDWorldmapTable")
    local data = g.invoke(s.worldmap_table, "GetDataNullable", two_ints, id, s.map_id)
    -- AzurLua may return a boxed default row when the map has no matching object.
    if data and g.invoke(data, "get_id", none) == id and g.invoke(data, "get_cityId", none) == s.map_id then
        return data
    end
end

local function fixed_object_position(s, id)
    local g = s.g
    s.spawn_positions = s.spawn_positions or {}
    local pos = s.spawn_positions[id]
    if pos then return pos end
    local data = fixed_object_row(s, id)
    if data then
        pos = g.invoke(data, "get_Position", none)
        s.spawn_positions[id] = pos
        return pos
    end
end

local function nest_member_aoi(g, aoi, member)
    local sid = g.invoke(member, "get_AOIItemSID", none)
    local item = sid and g.invoke(aoi, "GetAOIItem", int_arg, sid)
    if not item then return nil end
    local reason = g.get(item, "m_OutOfRangeReason")
    if g.get(item, "m_ExcludeFlag") or g.get(item, "m_IsBlockByCond")
        or reason == aoi_oor_exclude or reason == aoi_oor_disappear then return false end
    return item
end

local function unavailable_nest_member(g, member)
    if g.get(member, "m_IsInBattle") or g.get(member, "m_IsRemoving") then return true end
    -- The old EnemyUnit can still have a live entity or a cached spawn position
    -- for a frame after the game has already synchronized its death.
    local ok, dead = pcall(g.invoke, member, "IsDeadBySyncData", none)
    return ok and dead == true
end

local function live_member_position(g, members, slot, aoi)
    for i = 0, (members and g.invoke(members, "get_Count", none) or 0) - 1 do
        local member = g.invoke(members, "get_Item", int_arg, i)
        if member and g.invoke(member, "get_ObjIndex", none) == slot then
            local id = g.invoke(member, "get_EntityID", none)
            if unavailable_nest_member(g, member) then return false end
            if not id or id < 0 then return nil end
            if id == 0 then
                -- Missing AOI data still permits approaching a synchronized member.
                if aoi and nest_member_aoi(g, aoi, member) == false then return false end
            elseif not g.invoke(member, "IsAlive", none) then
                return false
            end
            return g.invoke(member, "GetPosition", none)
        end
    end
end

local function now_sec(s)
    local g = s and s.g
    if not g or not g.find then return nil end
    if s.time_class == nil then s.time_class = g.find("UnityEngine", "Time") or false end
    if not s.time_class then return nil end
    local ok, t = pcall(g.invoke, s.time_class, "get_realtimeSinceStartup", none)
    return ok and type(t) == "number" and t or nil
end

-- A visible roster and a spawn position can outlive a failed streaming visit.
-- Reject only those slots, not other pairs at the same nest.
local function member_key(group, slot)
    return group .. "[" .. slot .. "]"
end

local function timed_out_members(s, event_id, step)
    local root = s.marker_scene or s
    local failed = root.nest_timeouts and root.nest_timeouts[event_id]
    if not failed then return end
    local now = now_sec(root)
    if now and (not step or step == failed.step) then
        for key, member in pairs(failed.members) do
            if now < member.at or now - member.at >= nest_member_retry or M.nest_member_loaded(s, member) then
                failed.members[key] = nil
            end
        end
        if next(failed.members) then return failed.members end
    end
    root.nest_timeouts[event_id] = nil
end

local function nest_has_pair(s, rules, failed)
    local g = s.g
    local service = g.get(g.invoke(s.world, "get_service", none), "map")
    if not service or g.get(service, "m_ScenePrepared") ~= true then return false, "地图数据未就绪", false, 0 end
    local manager = g.invoke(s.world, "get_WorldMapMgr", none)
    local units = manager and g.get(manager, "m_AllWorldMapUnits")
    local aoi = g.invoke(s.world, "get_AOI", none)
    if aoi and g.invoke(aoi, "IsAOIPause", none) then aoi = nil end
    local cx, cy, cz = table.unpack(rules.center)
    local available, pending, missing = 0, 0, {}
    for _, slots in ipairs(rules.groups) do
        local id = slots[1]
        local record = g.invoke(service, "GetServerData", int_arg, id)
        if record and g.get(record, "mapId") ~= s.map_id then record = nil end
        if record and (g.get(record, "active") ~= true or g.get(record, "complete") ~= false) then
            missing[#missing + 1] = id .. " 未激活或已结束"
        else
            local sync = record and g.get(record, "_syncData")
            local visible = tostring(sync) == "Azur.Gameplay.World.Service.Map.EnemyGroupSync"
                and g.invoke(sync, "get_VisibleEnemies", none)
            local unit = units and g.invoke(units, "ContainsKey", int_arg, id)
                and g.invoke(units, "get_Item", int_arg, id)
            local group = unit and g.invoke(unit, "get_Group", none)
            local members = group and g.get(group, "m_EnemyUnitList")
            local blocked = unit and g.get(unit, "m_IsAOICreationBlockedByGroup")
            if not visible then
                missing[#missing + 1] = id .. (record and " 成员名单未同步" or " 无本图记录")
            end
            for i = 2, #slots do
                local slot = slots[i]
                local key = member_key(id, slot)
                if failed and failed[key] then
                    missing[#missing + 1] = key .. " 靠近后加载超时"
                elseif blocked then
                    missing[#missing + 1] = key .. " 被屏蔽"
                elseif visible and not g.invoke(visible, "Contains", int_arg, slot) then
                    missing[#missing + 1] = key .. " 不在名单"
                else
                    local pos = live_member_position(g, members, slot, aoi)
                    if pos == nil and visible then
                        pos = (g.get(record, "hasBornPositionSet") and g.get(record, "bornPosition"))
                            or fixed_object_position(s, id)
                    end
                    if pos == false then
                        missing[#missing + 1] = key .. " 当前不可参与"
                    elseif pos and not targets.distance(g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"),
                            cx, cy, cz, egg_pair_range) then
                        missing[#missing + 1] = key .. " 超出范围"
                    elseif not visible or not pos then
                        -- A missing roster is different from an explicitly empty one.
                        pending = pending + 1
                        if visible then missing[#missing + 1] = key .. " 位置未同步" end
                    else
                        available = available + 1
                        if available == 2 then return true, nil, false, available end
                    end
                end
            end
        end
    end
    return false, ("可配对 %d/2（%s）"):format(available, table.concat(missing, "、")), available + pending >= 2, available
end

local function nest_unit(s, event_id)
    if not event_id then return end
    local g = s.g
    local manager = g.invoke(s.world, "get_EEPMgr", none)
    local units = manager and g.get(manager, "m_ID2UnitDict")
    return units and g.invoke(units, "ContainsKey", int_arg, event_id)
        and g.invoke(units, "get_Item", int_arg, event_id)
end

-- A missing filter list is not evidence of an incomplete pair.
local function nest_pair_filter(g, process)
    local filter = g.get(process, "m_FilterLogic")
    local rules = filter and g.invoke(filter, "get_filterLogicList", none)
    for i = 0, math.min(rules and g.invoke(rules, "get_Count", none) or 0, 4) - 1 do
        local rule = g.invoke(rules, "get_Item", int_arg, i)
        local collection = g.invoke(rule, "get_collectionLogic", none)
        local ids = g.get(rule, "m_filteredEntityIds")
        if tostring(collection) == "Azur.Gameplay.Filter.NumIndividualsFilterCollectionLogic"
            and g.invoke(collection, "get_quantity", none) == 2 and ids then
            local count = g.invoke(ids, "get_Count", none)
            if count == 1 then return count, g.invoke(ids, "get_Item", int_arg, 0) end
            return count
        end
    end
end

-- A synchronized, unfinished event may need a visit to stream its process or
-- roster. "pending" allows a visit, never a manual trigger or pickup.
function M.nest_eligible(s, event_id, rules)
    local g = s.g
    local timeouts = (s.marker_scene or s).nest_timeouts
    local finished, confirming, event = M.nest_reward_state(s, event_id)
    if finished and s.collected_nests then s.collected_nests[event_id] = nil end
    if finished or confirming or (s.collected_nests and s.collected_nests[event_id]) then
        if timeouts then timeouts[event_id] = nil end
        return false, false, nil, "已结束或正在确认奖励", "closed"
    end
    local step = event and g.get(event, "step")
    if type(step) ~= "number" or step < 0 or g.get(event, "status") ~= egg_event_active then
        return false, false, nil, "事件未同步"
    end
    if step >= egg_reward_step then
        if timeouts then timeouts[event_id] = nil end
        return false, false, nil, "已进入奖励阶段", "reward"
    end
    local unit = nest_unit(s, event_id)
    local process = unit and g.invoke(unit, "get_process", none)
    local status = process and g.invoke(process, "GetStatus", none)
    if status == eep_process_ended then
        if timeouts then timeouts[event_id] = nil end
        return false, false, status, "产蛋流程已结束"
    end
    local started = status == eep_process_loading or status == eep_process_filtering or status == eep_process_running
    local loaded = started and g.invoke(unit, "get_isLoaded", none) == true
    local count = loaded and status == eep_process_filtering and nest_pair_filter(g, process)
    -- Once paired, the participants can leave the spawn roster during the performance.
    if loaded and (status == eep_process_running or (count and count >= 2)) then
        if timeouts then timeouts[event_id] = nil end
        return true, true, status
    end
    local failed = timed_out_members(s, event_id, step)
    if loaded and step > 0 and not failed then return true, true, status end
    if not rules or (process and not started and status ~= eep_process_idle) then
        return false, started, status, "当前阶段不可触发"
    end
    if step > 0 and not failed then
        -- A remote process can be idle even though the server already paired
        -- the participants. They need not still be on the spawn roster.
        return true, false, status, "等待产蛋流程恢复", "pending"
    end
    local paired, reason, pending = nest_has_pair(s, rules, failed)
    if pending or (paired and not process) then
        return true, false, status, reason or "产蛋事件未加载", "pending"
    end
    if not paired then return false, started, status, reason end
    return true, started, status, count and ("奇波筛选 %d/2"):format(count) or nil
end

function M.egg_scan_diagnostics(s, filter)
    if not s or not s.map_id then return "no_scene" end
    local g = s.g
    local wild_total, wild_matched = 0, 0
    local nest_in_units = 0
    for id, target in pairs(s.units or {}) do
        if target.kind == "egg" then
            wild_total = wild_total + 1
            if not filter or egg_filter.matches(filter, target, id) then
                wild_matched = wild_matched + 1
            end
        elseif target.kind == "egg_nest" then
            if not filter or egg_filter.matches(filter, target, id) then
                nest_in_units = nest_in_units + 1
            end
        end
    end
    local exploration = exploration_points[s.map_id]
    local nest_parts = {}
    for _, point in ipairs((exploration and exploration.egg_nest) or {}) do
        local nest_id, _, _, _, event_id, rules = table.unpack(point)
        local info = egg_filter.NEST_INFO and egg_filter.NEST_INFO[event_id]
        local label = info and info.name or tostring(event_id)
        local allowed = (not filter) or (filter.nests_enabled and (not filter.nest_events or filter.nest_events[event_id] == true))
        if not allowed then
            nest_parts[#nest_parts + 1] = label .. ":未选"
        else
            local unit = nest_unit(s, event_id)
            local process = unit and g.invoke(unit, "get_process", none)
            local finished, confirming, event = M.nest_reward_state(s, event_id)
            local ev_status = event and g.get(event, "status")
            local ev_step = event and g.get(event, "step")
            local collected = s.collected_nests and s.collected_nests[event_id]
            local has_nest_egg = s.nest_eggs and s.nest_eggs[nest_id]
            if not unit then
                nest_parts[#nest_parts + 1] = ("%s:no_unit(st=%s,step=%s)"):format(label, tostring(ev_status), tostring(ev_step))
            elseif not process then
                nest_parts[#nest_parts + 1] = ("%s:no_proc(st=%s,step=%s)"):format(label, tostring(ev_status), tostring(ev_step))
            elseif collected then
                nest_parts[#nest_parts + 1] = label .. ":本局已收"
            elseif finished or confirming then
                nest_parts[#nest_parts + 1] = ("%s:冷却/已领(st=%s,step=%s,cfm=%s)"):format(
                    label, tostring(ev_status), tostring(ev_step), tostring(confirming))
            else
                local proc_st = g.invoke(process, "GetStatus", none)
                local loaded = g.invoke(unit, "get_isLoaded", none) == true
                local eligible = M.nest_eligible(s, event_id, rules)
                local avail = 0
                if rules then
                    local _, _, _, cnt = nest_has_pair(s, rules)
                    avail = cnt or 0
                end
                nest_parts[#nest_parts + 1] = ("%s:%s(proc=%s,step=%s,ld=%s,pair=%s%s)"):format(
                    label,
                    eligible and "就绪" or (has_nest_egg and "已有蛋" or "跳过"),
                    tostring(proc_st), tostring(ev_step), loaded and "1" or "0", tostring(avail),
                    has_nest_egg and ",egg" or "")
            end
        end
    end
    return ("地图=%s · 筛选=%s · 野外蛋=%d/%d · 入队蛋窝=%d · 产蛋窝=[%s]"):format(
        tostring(s.map_id),
        filter and egg_filter.describe(filter) or "默认",
        wild_matched, wild_total, nest_in_units,
        table.concat(nest_parts, "; "))
end

function M.nest_diagnostics(s, nest)
    local g = s.g
    local unit = nest_unit(s, nest.event_id)
    local process = unit and g.invoke(unit, "get_process", none)
    local status = process and g.invoke(process, "GetStatus", none)
    local loaded = unit and g.invoke(unit, "get_isLoaded", none)
    local behavior = unit and g.get(unit, "m_EEPBehavior")
    local triggered = behavior and g.invoke(behavior, "get_m_Triggered", none)
    local parts = {("事件 %s · 流程 %s · 已加载 %s · 感应已触发 %s"):format(
        tostring(nest.event_id), tostring(status), tostring(loaded), tostring(triggered))}
    local filter = process and g.get(process, "m_FilterLogic")
    local rules = filter and g.invoke(filter, "get_filterLogicList", none)
    for i = 0, math.min(rules and g.invoke(rules, "get_Count", none) or 0, 4) - 1 do
        local rule = g.invoke(rules, "get_Item", int_arg, i)
        local ids = g.get(rule, "m_filteredEntityIds")
        local collection = g.invoke(rule, "get_collectionLogic", none)
        if tostring(collection) == "Azur.Gameplay.Filter.NumIndividualsFilterCollectionLogic" then
            parts[#parts + 1] = ("奇波筛选 %s/%s"):format(
                tostring(ids and g.invoke(ids, "get_Count", none)), tostring(g.invoke(collection, "get_quantity", none)))
        end
    end
    return table.concat(parts, " · ")
end

local function nest_member(s, group_id, slot)
    local g = s.g
    local unit = M.map_unit(s, group_id)
    local group = unit and g.invoke(unit, "get_Group", none)
    local members = group and g.get(group, "m_EnemyUnitList")
    for i = 0, (members and g.invoke(members, "get_Count", none) or 0) - 1 do
        local member = g.invoke(members, "get_Item", int_arg, i)
        if member and g.invoke(member, "get_ObjIndex", none) == slot then return member, unit end
    end
    return nil, unit
end

function M.nest_member_loaded(s, key)
    local member = nest_member(s, key.group_id, key.slot)
    return member ~= nil and (s.g.invoke(member, "get_EntityID", none) or 0) > 0
        and s.g.invoke(member, "IsAlive", none) == true and not unavailable_nest_member(s.g, member)
end

-- A loaded EEP can be stuck filtering with zero participants. Only a live
-- two-member filter is evidence of an empty/partial pair, never a missing list.
function M.nest_filter_state(s, nest)
    if not nest.nest_rules then return end
    local g = s.g
    local unit = nest_unit(s, nest.event_id)
    local process = unit and g.invoke(unit, "get_process", none)
    if not process or g.invoke(process, "GetStatus", none) ~= eep_process_filtering
        or g.invoke(unit, "get_isLoaded", none) ~= true then return end
    local finished, confirming = M.nest_reward_state(s, nest.event_id)
    if finished or confirming or M.nest_has_egg(s, nest) then return end
    return nest_pair_filter(g, process)
end

local function recovery_member(s, aoi, record, group_id, slot, matched_id)
    local g = s.g
    local member, unit = nest_member(s, group_id, slot)
    if unit and g.get(unit, "m_IsAOICreationBlockedByGroup") then return end
    local pos, entity_id, range
    if member then
        if unavailable_nest_member(g, member) then return end
        entity_id = g.invoke(member, "get_EntityID", none)
        if entity_id and entity_id > 0 then
            -- An empty filter may still have live, as yet unmatched, members.
            if matched_id and entity_id ~= matched_id then return end
            if not g.invoke(member, "IsAlive", none) then return end
        elseif entity_id == 0 then
            local item = nest_member_aoi(g, aoi, member)
            if item == false then return end
            if item then
                range = g.invoke(s.aoi_type, "GetCreateRange",
                    {"Lens.Gameplay.Modules.Azur.EAOICheckType"}, g.get(item, "m_CheckType"))
            end
        else
            return
        end
        pos = g.invoke(member, "GetPosition", none)
    end
    if not pos then
        -- Server visibility can precede the group or its individual member objects.
        pos = (g.get(record, "hasBornPositionSet") and g.get(record, "bornPosition"))
            or fixed_object_position(s, group_id)
    end
    if not pos then return end
    return {group_id = group_id, slot = slot, x = g.get(pos, "x"), y = g.get(pos, "y"),
            z = g.get(pos, "z"), range = range}, matched_id ~= nil and entity_id == matched_id
end

function M.nest_recovery_target(s, nest, previous, count, matched_id)
    if count == nil then count, matched_id = M.nest_filter_state(s, nest) end
    if count == 0 then
        matched_id = nil
    elseif count ~= 1 or type(matched_id) ~= "number" or matched_id <= 0 then
        return
    end
    local g = s.g
    local aoi = g.invoke(s.world, "get_AOI", none)
    if not aoi or g.invoke(aoi, "IsAOIPause", none) then return end
    s.aoi_type = s.aoi_type or g.find("Lens.Gameplay.Modules.Azur", "WorldAOIMgr")
    local service = g.get(g.invoke(s.world, "get_service", none), "map")
    if not service or g.get(service, "m_ScenePrepared") ~= true then return end
    local cx, cy, cz = table.unpack(nest.nest_rules.center)
    local present, missing = nil, {}
    local failed = timed_out_members(s, nest.event_id)
    for _, slots in ipairs(nest.nest_rules.groups) do
        local record = g.invoke(service, "GetServerData", int_arg, slots[1])
        if record and g.get(record, "mapId") == s.map_id and g.get(record, "active") == true
            and g.get(record, "complete") == false then
            local sync = g.get(record, "_syncData")
            local visible = tostring(sync) == "Azur.Gameplay.World.Service.Map.EnemyGroupSync"
                and g.invoke(sync, "get_VisibleEnemies", none)
            for j = 2, #slots do
                local slot = slots[j]
                if not (failed and failed[member_key(slots[1], slot)])
                    and visible and g.invoke(visible, "Contains", int_arg, slot) then
                    local candidate, matched = recovery_member(s, aoi, record, slots[1], slot, matched_id)
                    if candidate and targets.distance(candidate.x, candidate.y, candidate.z, cx, cy, cz, egg_pair_range) then
                        if matched then
                            present = candidate
                        elseif not previous or previous.group_id ~= slots[1] or previous.slot ~= slot then
                            missing[#missing + 1] = candidate
                        end
                    end
                end
            end
        end
    end
    if (count == 1 and not present) or not missing[1] then return end
    local pos = M.player(s)
    if not pos then return end
    local px, py, pz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
    local chosen, nearest
    for _, candidate in ipairs(missing) do
        local distance = (candidate.x - px)^2 + (candidate.y - py)^2 + (candidate.z - pz)^2
        if not nearest or distance < nearest then chosen, nearest = candidate, distance end
    end
    return {missing = chosen, present = present, previous = previous,
            center = {x = cx, y = cy, z = cz}, range = egg_pair_range}
end

function M.trigger_nest(s, nest, pos)
    local g = s.g
    local unit = nest_unit(s, nest.event_id)
    local process = unit and g.invoke(unit, "get_process", none)
    if not process then return false, "等待产蛋事件加载" end
    if g.invoke(process, "GetStatus", none) ~= eep_process_idle then return false, "产蛋事件已响应触发" end
    local behavior = g.get(unit, "m_EEPBehavior")
    if not behavior then return false, "等待产蛋感应器加载" end
    if g.invoke(behavior, "get_m_Triggered", none) ~= false then return false, "产蛋感应器已触发" end

    local data = g.invoke(unit, "get_createData", none)
    local range = data and g.invoke(data, "get_triggerCreateData", none)
    if tostring(range) ~= "Azur.Gameplay.Range.SphereRangeCreateData" then return false, "不支持的产蛋触发区域" end
    local center = g.invoke(range, "get_position", none)
    local radius = g.invoke(range, "get_radius", none)
    if not targets.distance(g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"),
        g.get(center, "x"), g.get(center, "y"), g.get(center, "z"), radius) then return false, "角色不在产蛋触发范围" end
    if M.map_id(s) ~= s.map_id then return false, "当前地图已切换" end
    local eligible, _, _, reason, state = M.nest_eligible(s, nest.event_id, nest.nest_rules)
    if not eligible or state == "pending" then return false, reason or "当前不满足产蛋条件" end
    if M.nest_has_egg(s, nest) then return false, "已有待拾取奇波蛋" end

    -- This is the callback registered with EEPBehavior.EventOnTrigger.
    g.invoke(unit, "OnTriggerEnter", none)
    return true
end

local function copy_units(units)
    local copy = {}
    for k, v in pairs(units) do copy[k] = v end
    return copy
end

-- A collection worker has its own snapshot. Invalidate the display independently,
-- including batches that can still read the same object from another source.
local function remove_pickup(root, original, id, kind)
    local target = original and original[id]
    if target and target.kind == kind then
        if root.units == original then root.units = copy_units(original) end
        root.units[id] = nil
    end
    local scan = root.scan
    if scan and not scan.gather then
        scan.removed = scan.removed or {}
        scan.removed[id] = kind
        if scan.matches[id] and scan.matches[id].kind == kind then scan.matches[id] = nil end
    end
end

function M.note_pickup(s, id, kind)
    local root = s.marker_scene or s
    local target = root.units and root.units[id]
    if kind == "egg" and target and target.kind == "egg" and target.nest_id then
        M.note_nest_pickup(s, target.nest_id, target.nest_event_id)
    end
    remove_pickup(root, root.units, id, kind)
end

-- Check a few existing icons before drawing, without waiting for all fixed
-- points, dynamic objects, enemy groups and playables to finish scanning.
function M.prune_pickups(s, enabled)
    local ids = s.pickup_ids
    if not ids or #ids == 0 then return end
    local g = s.g
    local service = g.get(g.invoke(s.world, "get_service", none), "map")
    local start, original = s.pickup_index or 1, s.units
    for i = start, math.min(start + 7, #ids) do
        local id = ids[i]
        local target = s.units[id]
        if target and enabled[target.kind] then
            local ok, done
            if target.playable_object then
                ok, done = pcall(g.invoke, target.playable_object,
                    target.legacy_playable and "get_Complete" or "get_StateComplete", none)
            elseif service then
                local state
                ok, state = pcall(object_state, g, service, id, target.kind)
                done = state == object_collected
            end
            if ok and done == true then
                if target.kind == "egg" and target.nest_id then
                    M.note_nest_pickup(s, target.nest_id, target.nest_event_id)
                end
                remove_pickup(s, original, id, target.kind)
            end
        end
        s.pickup_index = i == #ids and 1 or i + 1
    end
end

local function remove_nest(s, id, only_waiting)
    if s.units[id] and s.units[id].event_id and (not only_waiting or s.units[id].kind == "egg_nest") then
        s.units = copy_units(s.units)
        s.units[id] = nil
    end
    if s.scan and s.scan.matches[id] and s.scan.matches[id].event_id
        and (not only_waiting or s.scan.matches[id].kind == "egg_nest") then
        s.scan.nests[id], s.scan.matches[id] = nil, nil
    end
end

-- Losing a pair is reversible. Never mark a skipped nest as collected or erase a real egg.
function M.hide_waiting_nest(s, id)
    remove_nest(s, id, true)
    if s.marker_scene then remove_nest(s.marker_scene, id, true) end
end

function M.note_nest_timeout(s, id, nest, member)
    local root = s.marker_scene or s
    local at = now_sec(root)
    if not at then return end
    local _, _, event = M.nest_reward_state(s, nest.event_id)
    local step = event and s.g.get(event, "step")
    if type(step) ~= "number" then return end
    root.nest_timeouts = root.nest_timeouts or {}
    local failed = root.nest_timeouts[nest.event_id]
    if not failed or failed.step ~= step then
        failed = {step = step, members = {}}
        root.nest_timeouts[nest.event_id] = failed
    end
    local key = member_key(member.group_id, member.slot)
    failed.members[key] = {at = at, group_id = member.group_id, slot = member.slot}
    M.hide_waiting_nest(s, id)
    if s.scan and s.scan.nest_reasons then s.scan.nest_reasons[id] = key .. " 靠近后加载超时" end
end

-- A long gather move can defer the next full marker scan. Check one displayed
-- nest at a time, and discard any matching stale result still being scanned.
function M.prune_waiting_nest(s)
    local points = exploration_points[s.map_id]
    local nests = points and points.egg_nest
    if not nests or #nests == 0 then return end
    for _ = 1, #nests do
        s.nest_index = (s.nest_index or 0) % #nests + 1
        local id = nests[s.nest_index][1]
        local target = s.units[id]
        if target and target.kind == "egg_nest" then
            local eligible, _, _, reason = M.nest_eligible(s, target.event_id, target.nest_rules)
            if not eligible then
                M.hide_waiting_nest(s, id)
                return id, reason
            end
            return
        end
    end
end

function M.note_nest_pickup(s, id, event_id)
    if not event_id then return end
    s.collected_nests = s.collected_nests or {}
    s.collected_nests[event_id] = true
    remove_nest(s, id)
    if s.marker_scene then remove_nest(s.marker_scene, id) end
end

local function show_fixed_object(g, scan, id, kind, playable_id)
    -- Challenges, photos and gates use the playable ID for progress.
    if playable_id then
        local store = scan.playable_store
        if not store then return false end
        if kind == "challenge" then
            -- The challenge can be complete while its reward chest is still waiting to be opened.
            return g.invoke(store, "CheckAllRewardClaimed", uint_arg, playable_id) == false
        end
        if g.invoke(store, "CheckIsCompleted", uint_arg, playable_id) ~= false
            or g.invoke(store, "CheckIsFinish", uint_arg, playable_id) ~= false then return false end
        local unit = g.invoke(scan.playable_manager, "GetUnit", int_arg, playable_id)
        if unit and g.invoke(unit, "get_stateComplete", none) ~= false then return false end
        if kind == "portal" then
            local synced = g.invoke(store, "GetPlayableStep", uint_arg, playable_id)
            local live = synced
            if unit then live = g.invoke(unit, "get_stateStep", none) end
            if type(synced) ~= "number" or type(live) ~= "number" then return false end
            local phase = math.max(synced, live)
            return phase == gate_locked or phase == gate_pet_puzzle, phase
        end
        return true
    end
    return show_map_object(g, scan, id, kind)
end

local function valid_special_pos(g, pos)
    if not pos then return nil end
    local x, y, z = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
    if x ~= x or y ~= y or z ~= z then return nil end
    if x * x + y * y + z * z < 0.01 then return nil end
    return pos
end

local function cached_map_unit(s, cache, id)
    local g = s.g
    local units = cache and cache.unit_dict
    if units == nil then
        local ok_m, manager = pcall(g.invoke, s.world, "get_WorldMapMgr", none)
        local ok_u, dict = false, nil
        if ok_m and manager then ok_u, dict = pcall(g.get, manager, "m_AllWorldMapUnits") end
        units = (ok_u and dict) or false
        if cache then cache.unit_dict = units end
    end
    if not units then return nil end
    local ok_has, has = pcall(g.invoke, units, "ContainsKey", int_arg, id)
    if not ok_has or has ~= true then return nil end
    local ok_get, unit = pcall(g.invoke, units, "get_Item", int_arg, id)
    if not ok_get or not unit then return nil end
    local ok_d, disposed = pcall(g.invoke, unit, "IsDispose", none)
    return (not ok_d or disposed ~= true) and unit or nil
end

local function cached_special_position(s, service, record, id, unit)
    local g = s.g
    local dynamic = g.invoke(service, "GetDynamicData", int_arg, id)
    if dynamic then
        local map_id = g.get(dynamic, "mapId")
        if map_id == s.map_id then
            local pos = valid_special_pos(g, g.get(dynamic, "pos"))
            if pos then return pos end
        elseif map_id ~= 0 then
            -- An absent dynamic object is returned as a boxed default row with mapId 0.
            return
        end
    end
    if g.get(record, "hasBornPositionSet") then
        local pos = valid_special_pos(g, g.get(record, "bornPosition"))
        if pos then return pos end
    end
    local fixed = valid_special_pos(g, fixed_object_position(s, id))
    if fixed then return fixed end
    if unit then
        local ok_p, upos = pcall(g.invoke, unit, "GetCurrentPos", none)
        if ok_p then return valid_special_pos(g, upos) end
    end
end

local function is_special_type(value)
    -- EMonsterSpecialType has Color, Flash, FlashAndColor, Colorful and FlashAndColorful.
    return type(value) == "number" and value >= 1 and value <= 5
end

local function is_enemy_group_sync(sync)
    if not sync then return false, false end
    local class = tostring(sync)
    return class == enemy_group_sync or class == random_enemy_group_sync, class == random_enemy_group_sync
end

local function dict_int_lookup(g, dict, key)
    if not dict or type(key) ~= "number" or key <= 0 then return false, nil end
    local ok_has, has = pcall(g.invoke, dict, "ContainsKey", int_arg, key)
    if not ok_has or has ~= true then return false, nil end
    local ok_val, val = pcall(g.invoke, dict, "get_Item", int_arg, key)
    if not ok_val then return false, nil end
    return true, val
end

local function entity_caught(s, entity_id, cache)
    if type(entity_id) ~= "number" or entity_id <= 0 then return false end
    local g = s and s.g
    if not g or not g.invoke or not s.world then return false end
    local pcm = cache and cache.pcm
    if pcm == nil then
        local ok, mgr = pcall(g.invoke, s.world, "get_PetCatchManagerMgr", none)
        pcm = (ok and mgr) or false
        if cache then cache.pcm = pcm end
    end
    if not pcm then return false end
    local ok_gd, gd = pcall(g.get, pcm, "m_realTimeEntityToPetGuidDict")
    if ok_gd and gd then
        local has, guid = dict_int_lookup(g, gd, entity_id)
        if has and guid ~= nil and guid ~= 0 and tostring(guid) ~= "0" then return true end
    end
    local ok_sc, sc = pcall(g.get, pcm, "m_performSuccessCache")
    if ok_sc and sc then
        local has, succ = dict_int_lookup(g, sc, entity_id)
        if has and succ == true then return true end
    end
    return false
end

local function service_object_inactive(g, service, id)
    if not service then return false end
    local ok_a, active = pcall(g.invoke, service, "IsObjectActive", int_arg, id)
    if ok_a and active == false then return true end
    local ok_c, complete = pcall(g.invoke, service, "IsObjectComplete", int_arg, id)
    if ok_c and complete == true then return true end
    return false
end

local function read_special_fingerprint(g, sync)
    local is_group, is_random = is_enemy_group_sync(sync)
    if not is_group then return nil end
    local function num(method)
        local ok, v = pcall(g.invoke, sync, method, none)
        return ok and type(v) == "number" and v or nil
    end
    local fp = {
        special_type = num("get_SpecialType"),
        special_index = num("get_SpecialIndex"),
        special_value = num("get_SpecialValue"),
        colorful_id = num("get_ColorfulId"),
        random_group_id = is_random and num("RandomEnemyGroupId") or nil
    }
    if next(fp) == nil then return nil end
    return fp
end

local function fingerprint_changed(old_fp, new_fp)
    if not old_fp or not new_fp then return false end
    for k, old_v in pairs(old_fp) do
        local new_v = new_fp[k]
        if new_v ~= nil and new_v ~= old_v then return true end
    end
    return false
end

local function caught_special(s, id)
    local root = s and (s.marker_scene or s)
    local caught = root and root.caught_specials and root.caught_specials[id]
    if not caught then return root, nil end
    local t = caught.at and now_sec(root)
    if t and t - caught.at > caught_special_hold then
        root.caught_specials[id] = nil
        return root, nil
    end
    return root, caught
end

local function clear_caught_if_new_entity(s, id, slot, entity_id)
    if type(entity_id) ~= "number" or entity_id <= 0 then return end
    local root, caught = caught_special(s, id)
    if not caught or type(caught.entity_id) ~= "number" then return end
    if caught.slot ~= nil and slot ~= nil and caught.slot ~= slot then return end
    if entity_id ~= caught.entity_id then root.caught_specials[id] = nil end
end

-- Keep a caught/killed Special Kibo hidden while the server record remains stuck on the same
-- unchanged active/VisibleEnemies snapshot. Clear as soon as the record moves on or rolls a
-- different special variant so a respawn at the same map object ID is never suppressed.
function M.observe_caught_special(s, id, record, sync, remaining, slot)
    local root, caught = caught_special(s, id)
    if not caught then return false end
    local g = s.g
    if not record or not remaining or g.get(record, "active") ~= true or g.get(record, "complete") == true then
        root.caught_specials[id] = nil
        return false
    end
    if caught.slot ~= nil then
        local ok, contains = pcall(g.invoke, remaining, "Contains", int_arg, caught.slot)
        if ok and contains == false then
            root.caught_specials[id] = nil
            return false
        end
    end
    if caught.fp and sync and fingerprint_changed(caught.fp, read_special_fingerprint(g, sync)) then
        root.caught_specials[id] = nil
        return false
    end
    if slot ~= nil and caught.slot ~= nil and slot ~= caught.slot then return false end
    return true
end

function M.caught_special_hidden(s, id, slot)
    local _, caught = caught_special(s, id)
    if not caught then return false end
    if slot ~= nil and caught.slot ~= nil and slot ~= caught.slot then return false end
    return true
end

-- The HUD caches its layout by the identity of scene.units, so edits replace the table.
local function edit_special_markers(s, edit)
    local decisions = {}
    local function decide(id, target)
        local cached = decisions[id]
        if cached ~= nil then
            if cached == true then return target end
            return cached
        end
        local replacement = edit(id, target)
        if replacement == target then
            decisions[id] = true
        else
            decisions[id] = replacement or false
        end
        return replacement
    end
    local units = s.units
    if units then
        local copy, has_special
        for id, target in pairs(units) do
            local replacement = target
            if target.kind == "special_kibo" then replacement = decide(id, target) end
            if replacement and replacement.kind == "special_kibo" then has_special = true end
            if replacement ~= target then
                copy = copy or copy_units(units)
                copy[id] = replacement or nil
            end
        end
        if copy then s.units = copy end
        s.has_special_kibo = has_special == true
    else
        s.has_special_kibo = false
    end
    local scan = s.scan
    if scan and scan.matches and not scan.gather then
        for id, target in pairs(scan.matches) do
            if target.kind == "special_kibo" then
                local replacement = decide(id, target)
                if replacement ~= target then scan.matches[id] = replacement or nil end
            end
        end
    end
end

function M.clear_special_marker(s, id)
    if not s or not id then return end
    local root = s.marker_scene or s
    edit_special_markers(root, function(target_id, target)
        if target_id == id and not target.mythical then return false end
        return target
    end)
end

local function record_caught_entry(s, id, slot, entity_id, service)
    if not s or not id then return nil end
    local root = s.marker_scene or s
    if id == mythical_kibo_objects[root.map_id] then return nil end
    local fp
    local g = root.g
    if not service and g and g.invoke and root.world then
        local ok_svc, svc = pcall(g.invoke, root.world, "get_service", none)
        service = ok_svc and svc and g.get(svc, "map") or nil
    end
    if service and g and g.invoke then
        local ok_r, rec = pcall(g.invoke, service, "GetServerData", int_arg, id)
        local sync = ok_r and rec and g.get(rec, "_syncData") or nil
        if sync then fp = read_special_fingerprint(g, sync) end
    end
    root.caught_specials = root.caught_specials or {}
    root.caught_specials[id] = {slot = slot, entity_id = entity_id, fp = fp, at = now_sec(root)}
    return root
end

function M.note_special_caught(s, id, slot, entity_id)
    local root = record_caught_entry(s, id, slot, entity_id)
    if root then M.clear_special_marker(root, id) end
end

local function unwrap_entity_handle(g, h)
    if not h then return nil end
    local ok_iv, valid = pcall(g.invoke, h, "IsValid", none)
    if ok_iv and type(valid) == "boolean" then
        if not valid then return nil end
        local ok_e, ent = pcall(g.invoke, h, "get_entity", none)
        return ok_e and ent or nil
    end
    return tostring(h) ~= entity_handle_class and h or nil
end

local function member_liveness(s, mem, cache)
    local g = s.g
    local ok_h, h = pcall(g.invoke, mem, "get_monsterEntity", none)
    local ment = ok_h and unwrap_entity_handle(g, h) or nil
    local entity_id, st_data, pos
    if ment then
        local ok_md, mdata = pcall(g.get, ment, "data")
        if ok_md and mdata then
            local ok_eid, eid = pcall(g.invoke, mdata, "get_entityId", none)
            if ok_eid and type(eid) == "number" and eid > 0 then entity_id = eid end
            local ok_sd, sd = pcall(g.invoke, mdata, "get_SpecialTypeParam", none)
            if ok_sd and is_special_type(sd) then st_data = sd end
            local ok_dp, dp = pcall(g.invoke, mdata, "GetPosition", none)
            if ok_dp then pos = valid_special_pos(g, dp) end
            if entity_caught(s, entity_id, cache) then return "caught", entity_id, true, pos, st_data end
            local ok_dis, dis = pcall(g.get, ment, "m_IsDisappearing")
            local ok_wd, wd = pcall(g.invoke, mdata, "get_isWaitDelete", none)
            if (ok_dis and dis == true) or (ok_wd and wd == true) then
                return "dead", entity_id, true, pos, st_data
            end
            local ok_ap, ap = pcall(g.invoke, mdata, "get_aliveProperty", none)
            if ok_ap and ap then
                local ok_hp, hp = pcall(g.invoke, ap, "get_TotalHp", none)
                local ok_mhp, mhp = pcall(g.invoke, ap, "get_totalMaxHp", none)
                if ok_hp and type(hp) == "number" then
                    if ok_mhp and type(mhp) == "number" and mhp > 0 and hp <= 0 then
                        return "dead", entity_id, true, pos, st_data
                    end
                    if hp > 0 then
                        if not pos then
                            local ok_mp, mp = pcall(g.invoke, mem, "GetPosition", none)
                            if ok_mp then pos = valid_special_pos(g, mp) end
                        end
                        return "alive", entity_id, true, pos, st_data
                    end
                end
            end
        end
    end
    local ok_ds, dead_sync = pcall(g.invoke, mem, "IsDeadBySyncData", none)
    if ok_ds and dead_sync == true then return "dead", entity_id, ment ~= nil, pos, st_data end
    local ok_rm, removing = pcall(g.get, mem, "m_IsRemoving")
    if ok_rm and removing == true then return "dead", entity_id, ment ~= nil, pos, st_data end
    local ok_a, alive = pcall(g.invoke, mem, "IsAlive", none)
    if ok_a and alive == false then return "dead", entity_id, ment ~= nil, pos, st_data end
    if not pos then
        local ok_mp, mp = pcall(g.invoke, mem, "GetPosition", none)
        if ok_mp then pos = valid_special_pos(g, mp) end
    end
    return "alive", entity_id, ment ~= nil, pos, st_data
end

-- Inspects a loaded WorldEnemyGroup for the synced special slot and any live special member.
-- Only probes monster entities for the wanted slot or members carrying SpecialTypeParam.
function M.inspect_special_unit(s, id, wanted_slot, remaining, unit, cache)
    local g = s.g
    unit = unit or cached_map_unit(s, cache, id)
    if not unit then return nil, nil, false, false, nil end
    local ok_grp, grp = pcall(g.invoke, unit, "get_Group", none)
    if not ok_grp or not grp then return nil, nil, false, false, nil end
    local ok_l, list = pcall(g.get, grp, "m_EnemyUnitList")
    local count = ok_l and list and select(2, pcall(g.invoke, list, "get_Count", none))
    local wanted, live_special, wanted_dead, wanted_caught, wanted_eid = nil, nil, false, false, nil
    local dead_slots
    if type(count) == "number" and count > 0 then
        for i = 0, count - 1 do
            local mem = g.invoke(list, "get_Item", int_arg, i)
            if mem then
                local ok_s, slot = pcall(g.invoke, mem, "get_ObjIndex", none)
                slot = ok_s and type(slot) == "number" and slot or nil
                local ok_st, st = pcall(g.invoke, mem, "get_SpecialTypeParam", none)
                st = ok_st and is_special_type(st) and st or nil
                local is_wanted = wanted_slot ~= nil and slot == wanted_slot
                if is_wanted or st ~= nil then
                    local state, eid, has_ent, pos, st_data = member_liveness(s, mem, cache)
                    local eff_st = st_data or st
                    if state ~= "alive" then
                        if slot ~= nil then
                            dead_slots = dead_slots or {}
                            dead_slots[slot] = true
                        end
                        if is_wanted then
                            wanted_dead = true
                            wanted_eid = eid or wanted_eid
                            if state == "caught" then wanted_caught = true end
                        end
                    else
                        local hit = {
                            slot = slot, special_type = eff_st, entity_id = eid, has_entity = has_ent,
                            pos = pos,
                            x = pos and g.get(pos, "x") or nil,
                            y = pos and g.get(pos, "y") or nil,
                            z = pos and g.get(pos, "z") or nil
                        }
                        if is_wanted and not wanted then wanted = hit end
                        if eff_st ~= nil and slot ~= nil and not live_special then
                            local visible = has_ent or not remaining
                            if not visible then
                                local ok_c, has = pcall(g.invoke, remaining, "Contains", int_arg, slot)
                                visible = ok_c and has == true
                            end
                            if visible then live_special = hit end
                        end
                    end
                end
            end
        end
    end
    if not live_special and remaining then
        local ok_gst, grp_st = pcall(g.get, grp, "m_SpecialTypeParam")
        local ok_gsi, grp_si = pcall(g.get, grp, "m_SpecialIndex")
        if ok_gst and is_special_type(grp_st) and ok_gsi and type(grp_si) == "number" and grp_si >= 0
            and grp_si ~= wanted_slot and not (dead_slots and dead_slots[grp_si]) then
            local ok_c, has = pcall(g.invoke, remaining, "Contains", int_arg, grp_si)
            if ok_c and has == true then
                local ok_p, upos = pcall(g.invoke, unit, "GetCurrentPos", none)
                local pos = ok_p and valid_special_pos(g, upos) or nil
                live_special = {
                    slot = grp_si, special_type = grp_st, pos = pos,
                    x = pos and g.get(pos, "x") or nil,
                    y = pos and g.get(pos, "y") or nil,
                    z = pos and g.get(pos, "z") or nil
                }
            end
        end
    end
    return wanted, live_special, wanted_dead, wanted_caught, wanted_eid
end

-- Scans EntityManager.m_monsterList (only live monsters loaded in AOI) to catch both
-- freshly spawned special Kibos whose ObjectServerData._syncData still reports Normal and
-- manual catches confirmed in PetCatchManagerMgr before VisibleEnemies clears.
function M.collect_live_monster_specials(s, out, cache)
    local g = s and s.g
    if not g or not g.find or not g.invoke then return end
    if s.world_manager_class == nil then
        s.world_manager_class = g.find("Lens.Gameplay.Modules.BigWorld", "WorldManager") or false
    end
    if not s.world_manager_class then return end
    local ok_wm, wm = pcall(g.invoke, s.world_manager_class, "get_Instance", none)
    if not ok_wm or not wm then return end
    local ok_em, em = pcall(g.get, wm, "m_entityManager")
    if not ok_em or not em then return end
    local ok_ml, mlist = pcall(g.get, em, "m_monsterList")
    if not ok_ml or not mlist then return end
    local ok_mc, mcnt = pcall(g.invoke, mlist, "get_Count", none)
    if not ok_mc or type(mcnt) ~= "number" or mcnt <= 0 then return end
    local limit = math.min(mcnt, live_monster_limit)
    local mythical_id = mythical_kibo_objects[s.map_id]
    for i = 0, limit - 1 do
        local ok_h, h = pcall(g.invoke, mlist, "get_Item", int_arg, i)
        local ment = ok_h and unwrap_entity_handle(g, h) or nil
        local ok_md, mdata = false, nil
        if ment then ok_md, mdata = pcall(g.get, ment, "data") end
        if ok_md and mdata then
            local ok_camp, camp = pcall(g.invoke, mdata, "get_campType", none)
            if ok_camp and (camp == camp_monster or camp == camp_monster2) then
                local ok_bu, belong = pcall(g.invoke, mdata, "get_BelongUnit", none)
                if ok_bu and belong then
                    local ok_st1, st1 = pcall(g.invoke, belong, "get_SpecialTypeParam", none)
                    local ok_st2, st2 = pcall(g.invoke, mdata, "get_SpecialTypeParam", none)
                    local st = (ok_st2 and is_special_type(st2) and st2)
                        or (ok_st1 and is_special_type(st1) and st1) or nil
                    if st then
                        local ok_oid, wmid = pcall(g.invoke, belong, "get_ObjID", none)
                        if not (ok_oid and type(wmid) == "number" and wmid > 0) then
                            local ok_bg, bg = pcall(g.invoke, belong, "get_BelongGroup", none)
                            if ok_bg and bg then ok_oid, wmid = pcall(g.invoke, bg, "get_ObjID", none) end
                        end
                        if ok_oid and type(wmid) == "number" and wmid > 0 and wmid ~= mythical_id then
                            local ok_sl, slot = pcall(g.invoke, belong, "get_ObjIndex", none)
                            slot = ok_sl and type(slot) == "number" and slot or nil
                            local ok_eid, eid = pcall(g.invoke, mdata, "get_entityId", none)
                            eid = ok_eid and type(eid) == "number" and eid > 0 and eid or nil
                            if entity_caught(s, eid, cache) then
                                M.note_special_caught(s, wmid, slot, eid)
                            else
                                local ok_dis, dis = pcall(g.get, ment, "m_IsDisappearing")
                                local ok_wd, wd = pcall(g.invoke, mdata, "get_isWaitDelete", none)
                                local ok_ap, ap = pcall(g.invoke, mdata, "get_aliveProperty", none)
                                local ok_hp, hp = false, nil
                                if ok_ap and ap then ok_hp, hp = pcall(g.invoke, ap, "get_TotalHp", none) end
                                if not (ok_dis and dis == true) and not (ok_wd and wd == true)
                                    and ok_hp and type(hp) == "number" and hp > 0 then
                                    clear_caught_if_new_entity(s, wmid, slot, eid)
                                    if not M.caught_special_hidden(s, wmid, slot) then
                                        local ok_dp, dp = pcall(g.invoke, mdata, "GetPosition", none)
                                        local pos = ok_dp and valid_special_pos(g, dp) or nil
                                        if not pos then
                                            local ok_bp, bp = pcall(g.invoke, belong, "GetPosition", none)
                                            if ok_bp then pos = valid_special_pos(g, bp) end
                                        end
                                        if pos and out then
                                            out[#out + 1] = {
                                                id = wmid, slot = slot, special_type = st,
                                                entity_id = eid, from_live = true, pos = pos,
                                                x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")
                                            }
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

local function special_vector(s, x, y, z)
    local g = s and s.g
    if not g or not g.find or not g.new then return nil end
    s.vector = s.vector or g.find("UnityEngine", "Vector3")
    if not s.vector then return nil end
    return g.new(s.vector, single3, x, y, z)
end

local function valid_xyz(x, y, z)
    return type(x) == "number" and type(y) == "number" and type(z) == "number"
        and x == x and y == y and z == z and x * x + y * y + z * z >= 0.01
end

function M.note_special_seen(s, id, slot, x, y, z, entity_id)
    if not s or not s.units or type(id) ~= "number" or id <= 0 then return end
    local root = s.marker_scene or s
    if id == mythical_kibo_objects[root.map_id] or not valid_xyz(x, y, z) then return end
    clear_caught_if_new_entity(root, id, slot, entity_id)
    if entity_caught(root, entity_id) then
        M.note_special_caught(root, id, slot, entity_id)
        return
    end
    if M.caught_special_hidden(root, id, slot) or not root.special_kibo_enabled then return end
    local existing = root.units[id]
    if existing then
        if existing.kind ~= "special_kibo" or existing.mythical then return end
        local dx, dy, dz = x - (existing.x or 0), y - (existing.y or 0), z - (existing.z or 0)
        if dx * dx + dy * dy + dz * dz <= 1 and existing.entity_id == entity_id then return end
    end
    local pos = special_vector(root, x, y, z)
    if not pos then return end
    local target = {
        kind = "special_kibo", mythical = false, slot = slot, entity_id = entity_id,
        from_live = true, pos = pos, x = x, y = y, z = z
    }
    local copy = copy_units(root.units)
    copy[id] = target
    root.units = copy
    root.has_special_kibo = true
    local scan = root.scan
    if scan and scan.matches and not scan.gather and (not scan.matches[id] or scan.matches[id].kind == "special_kibo") then
        scan.matches[id] = target
    end
end

-- Apply each Kibo scan immediately, including while the display scan is between batches.
-- specials: {id, slot, x, y, z, entity_id, from_live}; checked[id] = true when state is known.
function M.sync_special_kibo(s, specials, checked)
    if not s or not s.units then return end
    local root = s.marker_scene or s
    local found, present = {}, {}
    for _, sp in ipairs(specials or {}) do
        if sp.id then
            clear_caught_if_new_entity(root, sp.id, sp.slot, sp.entity_id)
            if not M.caught_special_hidden(root, sp.id, sp.slot) then
                present[sp.id] = true
                if valid_xyz(sp.x, sp.y, sp.z) and not found[sp.id] then
                    found[sp.id] = sp
                end
            end
        end
    end
    edit_special_markers(root, function(id, target)
        if target.mythical then return target end
        if M.caught_special_hidden(root, id, target.slot) then return false end
        local sp = found[id]
        if not sp then
            if checked and checked[id] and not present[id] then return false end
            return target
        end
        local dx, dy, dz = sp.x - (target.x or 0), sp.y - (target.y or 0), sp.z - (target.z or 0)
        if dx * dx + dy * dy + dz * dz <= 1 and target.slot == sp.slot and target.entity_id == sp.entity_id
            and (not target.from_live) == (not sp.from_live) then
            return target
        end
        local pos = sp.pos or special_vector(root, sp.x, sp.y, sp.z)
        if not pos then return target end
        return {
            kind = "special_kibo", mythical = false, slot = sp.slot, entity_id = sp.entity_id,
            from_live = sp.from_live, pos = pos, x = sp.x, y = sp.y, z = sp.z
        }
    end)
    if not root.special_kibo_enabled then return end
    local units, copy = root.units, nil
    local matches = root.scan and not root.scan.gather and root.scan.matches
    for id, sp in pairs(found) do
        if not units[id] then
            local pos = sp.pos or special_vector(root, sp.x, sp.y, sp.z)
            if pos then
                copy = copy or copy_units(units)
                local target = {
                    kind = "special_kibo", mythical = false, slot = sp.slot, entity_id = sp.entity_id,
                    from_live = sp.from_live, pos = pos, x = sp.x, y = sp.y, z = sp.z
                }
                copy[id] = target
                if matches and not matches[id] then matches[id] = target end
            end
        end
    end
    if copy then
        root.units = copy
        root.has_special_kibo = true
    end
end

local function make_special_match(g, mythical, slot, entity_id, from_live, pos)
    return {
        kind = "special_kibo", mythical = mythical, slot = slot, entity_id = entity_id,
        from_live = from_live or nil, pos = pos,
        x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")
    }
end

local function remember_special_record(s, scan, record, pos, from_snapshot)
    local g = s.g
    if not record or g.get(record, "mapId") ~= s.map_id then return end
    local id = g.get(record, "objectId")
    if type(id) ~= "number" or id <= 0 or scan.matches[id] then return end
    local has_caught = s.caught_specials and s.caught_specials[id] ~= nil
    if from_snapshot and has_caught then
        local ok_f, fresh = pcall(g.invoke, scan.service, "GetServerData", int_arg, id)
        if ok_f then record = fresh end
        if not record or g.get(record, "mapId") ~= s.map_id then
            M.observe_caught_special(s, id, nil, nil, nil)
            return
        end
    end
    if g.get(record, "active") ~= true or g.get(record, "complete") ~= false then
        if has_caught then M.observe_caught_special(s, id, record, nil, nil) end
        return
    end
    local sync = g.get(record, "_syncData")
    if not is_enemy_group_sync(sync) then return end
    local mythical = id == mythical_kibo_objects[s.map_id]
    if not mythical and not is_special_type(g.invoke(sync, "get_SpecialType", none)) then
        if has_caught then M.observe_caught_special(s, id, record, sync, nil) end
        return
    end
    if from_snapshot and not has_caught then
        local ok_f, fresh = pcall(g.invoke, scan.service, "GetServerData", int_arg, id)
        if ok_f then record = fresh end
        if not record or g.get(record, "mapId") ~= s.map_id or g.get(record, "active") ~= true
            or g.get(record, "complete") ~= false then
            M.observe_caught_special(s, id, nil, nil, nil)
            return
        end
        sync = g.get(record, "_syncData")
        if not is_enemy_group_sync(sync) then return end
        if not mythical and not is_special_type(g.invoke(sync, "get_SpecialType", none)) then
            M.observe_caught_special(s, id, record, sync, nil)
            return
        end
    end
    if service_object_inactive(g, scan.service, id) then
        M.observe_caught_special(s, id, nil, nil, nil)
        return
    end
    local remaining = g.invoke(sync, "get_VisibleEnemies", none)
    if not remaining then return end
    local slot, entity_id, from_live
    if mythical then
        -- These single-member groups use a randomized birth position. The map table stores a default position.
        if not g.get(record, "hasBornPositionSet") or g.invoke(remaining, "get_Count", none) == 0 then return end
        pos = g.get(record, "bornPosition")
    else
        local special_index = g.invoke(sync, "get_SpecialIndex", none)
        -- A group may stay active with its original variant type after its special member is caught.
        if not g.invoke(remaining, "Contains", int_arg, special_index) then
            if has_caught then M.observe_caught_special(s, id, record, sync, remaining) end
            return
        end
        local unit = cached_map_unit(s, scan, id)
        local wanted, live_special, wanted_dead, wanted_caught, wanted_eid
        if unit then
            local ok_l, w, ls, wd, wc, we = pcall(M.inspect_special_unit, s, id, special_index, remaining, unit, scan)
            if ok_l then wanted, live_special, wanted_dead, wanted_caught, wanted_eid = w, ls, wd, wc, we end
        end
        if wanted and wanted.entity_id then clear_caught_if_new_entity(s, id, special_index, wanted.entity_id) end
        local blocked = M.observe_caught_special(s, id, record, sync, remaining, special_index)
        if not blocked and wanted_dead then
            if wanted_caught then record_caught_entry(s, id, special_index, wanted_eid, scan.service) end
            blocked = true
        end
        if blocked then
            if live_special and live_special.slot ~= nil and live_special.slot ~= special_index then
                if live_special.entity_id then clear_caught_if_new_entity(s, id, live_special.slot, live_special.entity_id) end
                if not M.caught_special_hidden(s, id, live_special.slot) then
                    slot, entity_id, from_live = live_special.slot, live_special.entity_id, true
                    pos = live_special.pos or valid_special_pos(g, pos)
                        or cached_special_position(s, scan.service, record, id, unit)
                else
                    return
                end
            else
                return
            end
        else
            slot = special_index
            entity_id = wanted and wanted.entity_id or nil
            pos = (wanted and wanted.pos) or valid_special_pos(g, pos)
                or cached_special_position(s, scan.service, record, id, unit)
                or (live_special and live_special.pos)
        end
    end
    if pos then
        scan.matches[id] = make_special_match(g, mythical, slot, entity_id, from_live, pos)
    end
end

local function check_enemy_group_unit(s, scan, unit)
    local g = s.g
    local ok_id, id = pcall(g.invoke, unit, "get_WorldMapId", none)
    if not ok_id or type(id) ~= "number" or id <= 0 or scan.matches[id] or id == mythical_kibo_objects[s.map_id] then
        return
    end
    local ok_us, unit_sync = pcall(g.get, unit, "m_SyncData")
    local unit_st, unit_si
    if ok_us and is_enemy_group_sync(unit_sync) then
        local ok_st, st = pcall(g.invoke, unit_sync, "get_SpecialType", none)
        local ok_si, si = pcall(g.invoke, unit_sync, "get_SpecialIndex", none)
        if ok_st and is_special_type(st) then unit_st, unit_si = st, ok_si and si or nil end
    end
    local grp_st, grp_si
    if not unit_st then
        local ok_grp, grp = pcall(g.invoke, unit, "get_Group", none)
        if ok_grp and grp then
            local ok_gst, gst = pcall(g.get, grp, "m_SpecialTypeParam")
            local ok_gsi, gsi = pcall(g.get, grp, "m_SpecialIndex")
            if ok_gst and is_special_type(gst) and ok_gsi and type(gsi) == "number" and gsi >= 0 then
                grp_st, grp_si = gst, gsi
            end
        end
    end
    if not unit_st and not grp_st then return end
    if service_object_inactive(g, scan.service, id) then
        M.observe_caught_special(s, id, nil, nil, nil)
        return
    end
    local ok_r, record = pcall(g.invoke, scan.service, "GetServerData", int_arg, id)
    if not ok_r then record = nil end
    if record and (g.get(record, "mapId") ~= s.map_id or g.get(record, "active") ~= true
        or g.get(record, "complete") == true) then
        M.observe_caught_special(s, id, record, nil, nil)
        return
    end
    local rec_sync = record and g.get(record, "_syncData") or nil
    local sync = (is_enemy_group_sync(rec_sync) and rec_sync) or (unit_st and unit_sync) or nil
    local ok_rem, remaining
    if unit_st and unit_sync then
        ok_rem, remaining = pcall(g.invoke, unit_sync, "get_VisibleEnemies", none)
    end
    if (not ok_rem or not remaining) and sync then
        ok_rem, remaining = pcall(g.invoke, sync, "get_VisibleEnemies", none)
    end
    local slot = unit_st and unit_si or grp_si
    if type(slot) ~= "number" or not remaining or g.invoke(remaining, "Contains", int_arg, slot) ~= true then
        return
    end
    local ok_l, wanted, _, wanted_dead, wanted_caught, wanted_eid =
        pcall(M.inspect_special_unit, s, id, slot, remaining, unit, scan)
    if not ok_l then wanted, wanted_dead = nil, false end
    if wanted and wanted.entity_id then clear_caught_if_new_entity(s, id, slot, wanted.entity_id) end
    if record and sync and M.observe_caught_special(s, id, record, sync, remaining, slot) then return end
    if M.caught_special_hidden(s, id, slot) then return end
    if wanted_dead then
        if wanted_caught then record_caught_entry(s, id, slot, wanted_eid, scan.service) end
        return
    end
    local ok_up, upos = pcall(g.invoke, unit, "GetCurrentPos", none)
    local pos = (wanted and wanted.pos)
        or (record and cached_special_position(s, scan.service, record, id, unit))
        or (ok_up and valid_special_pos(g, upos) or nil)
    if not pos then return end
    local rec_synced = false
    if is_enemy_group_sync(rec_sync) then
        local ok_rst, rst = pcall(g.invoke, rec_sync, "get_SpecialType", none)
        rec_synced = ok_rst and is_special_type(rst)
    end
    scan.matches[id] = make_special_match(g, false, slot, wanted and wanted.entity_id or nil, not rec_synced, pos)
end

local function apply_live_monster_specials(s, scan)
    local live = {}
    M.collect_live_monster_specials(s, live, scan)
    for _, sp in ipairs(live) do
        local existing = scan.matches[sp.id]
        if not existing then
            scan.matches[sp.id] = make_special_match(s.g, false, sp.slot, sp.entity_id, true, sp.pos)
        elseif existing.kind == "special_kibo" and not existing.mythical then
            existing.pos, existing.x, existing.y, existing.z = sp.pos, sp.x, sp.y, sp.z
            existing.slot, existing.entity_id = sp.slot or existing.slot, sp.entity_id or existing.entity_id
        end
    end
end

local function special_still_valid(s, service, id, target, cache)
    local g = s.g
    if service_object_inactive(g, service, id) then
        M.observe_caught_special(s, id, nil, nil, nil)
        return false
    end
    local ok_r, record = pcall(g.invoke, service, "GetServerData", int_arg, id)
    if not ok_r then return true end
    if target.mythical then
        if not record or g.get(record, "mapId") ~= s.map_id or g.get(record, "active") ~= true
            or g.get(record, "complete") ~= false or not g.get(record, "hasBornPositionSet") then
            return false
        end
        local sync = g.get(record, "_syncData")
        if not is_enemy_group_sync(sync) then return false end
        local remaining = g.invoke(sync, "get_VisibleEnemies", none)
        return remaining ~= nil and g.invoke(remaining, "get_Count", none) > 0
    end
    if target.from_live then
        if record and (g.get(record, "mapId") ~= s.map_id or g.get(record, "active") ~= true
            or g.get(record, "complete") == true) then
            M.observe_caught_special(s, id, record, nil, nil)
            return false
        end
        if target.entity_id and entity_caught(s, target.entity_id, cache) then
            record_caught_entry(s, id, target.slot, target.entity_id, service)
            return false
        end
        local unit = target.slot ~= nil and cached_map_unit(s, cache, id) or nil
        if unit then
            local ok_l, wanted, _, wanted_dead, wanted_caught, wanted_eid =
                pcall(M.inspect_special_unit, s, id, target.slot, nil, unit, cache)
            if ok_l then
                if wanted and wanted.entity_id then clear_caught_if_new_entity(s, id, target.slot, wanted.entity_id) end
                if M.caught_special_hidden(s, id, target.slot) then return false end
                if wanted_dead then
                    if wanted_caught then record_caught_entry(s, id, target.slot, wanted_eid, service) end
                    return false
                end
                return true, wanted and wanted.pos or nil
            end
        end
        return not M.caught_special_hidden(s, id, target.slot)
    end
    if not record or g.get(record, "mapId") ~= s.map_id or g.get(record, "active") ~= true
        or g.get(record, "complete") ~= false then
        M.observe_caught_special(s, id, record, nil, nil)
        return false
    end
    local sync = g.get(record, "_syncData")
    if not is_enemy_group_sync(sync) or not is_special_type(g.invoke(sync, "get_SpecialType", none)) then
        M.observe_caught_special(s, id, record, sync, nil)
        return false
    end
    local remaining = g.invoke(sync, "get_VisibleEnemies", none)
    local special_index = g.invoke(sync, "get_SpecialIndex", none)
    if not remaining or g.invoke(remaining, "Contains", int_arg, special_index) ~= true then
        M.observe_caught_special(s, id, record, sync, remaining)
        return false
    end
    local unit = cached_map_unit(s, cache, id)
    if unit then
        local ok_l, wanted, _, wanted_dead, wanted_caught, wanted_eid =
            pcall(M.inspect_special_unit, s, id, special_index, remaining, unit, cache)
        if ok_l then
            if wanted and wanted.entity_id then clear_caught_if_new_entity(s, id, special_index, wanted.entity_id) end
            if M.observe_caught_special(s, id, record, sync, remaining, special_index) then return false end
            if wanted_dead then
                if wanted_caught then record_caught_entry(s, id, special_index, wanted_eid, service) end
                return false
            end
            return true, wanted and wanted.pos or nil
        end
    end
    return not M.observe_caught_special(s, id, record, sync, remaining, special_index)
end

function M.prune_special_kibo(s)
    if not s or not s.has_special_kibo or not s.units then return end
    local g = s.g
    local ok_svc, svc = pcall(g.invoke, s.world, "get_service", none)
    local service = ok_svc and svc and g.get(svc, "map") or nil
    if not service then return end
    local cache = {}
    edit_special_markers(s, function(id, target)
        local ok, valid, live_pos = pcall(special_still_valid, s, service, id, target, cache)
        if ok and valid == false then return false end
        if ok and live_pos then
            local lx, ly, lz = g.get(live_pos, "x"), g.get(live_pos, "y"), g.get(live_pos, "z")
            local dx, dy, dz = lx - (target.x or 0), ly - (target.y or 0), lz - (target.z or 0)
            if dx * dx + dy * dy + dz * dz > 1 then
                return make_special_match(g, target.mythical, target.slot, target.entity_id, target.from_live, live_pos)
            end
        end
        return target
    end)
end

local function add_dynamic_special_kibo(s, scan, id, data)
    local g = s.g
    remember_special_record(s, scan, g.invoke(scan.service, "GetServerData", int_arg, id), g.get(data, "pos"), false)
end

-- Keep the previous snapshot visible until every cursor reaches the end.
-- Poll once per four entries to bound the cost of reading the Unity clock.
local function pause_scan(s, scan, cursor, i)
    if s.frame and (i - scan[cursor]) % 4 == 0 and s.frame.expired() then
        scan[cursor] = i
        return true
    end
end

local function scan_special_records(s, scan)
    local g = s.g
    if scan.special_records_pending then
        scan.special_records_pending = nil
        if g.get(scan.service, "m_ScenePrepared") ~= true then return false end
        begin_special_records(s, scan)
        if not scan.special_records then return false end
    end
    local limit = math.min(scan.special_index + 40, scan.special_count)
    for i = scan.special_index, limit - 1 do
        if pause_scan(s, scan, "special_index", i) then return true end
        local record = g.invoke(scan.special_records, "GetValue", int_arg, i)
        remember_special_record(s, scan, record, nil, true)
    end
    scan.special_index = limit
    return limit < scan.special_count
end

local function scan_nest_pickups(s, scan)
    if not scan.egg_nests or (not scan.egg and not next(scan.nests)) then return false end
    if not scan.interact_index then
        local _, array, count = M.interactions(s)
        scan.interacts, scan.interact_count, scan.interact_index = array, count or 0, 0
    end
    local g = s.g
    local stop = math.min(scan.interact_index + 40, scan.interact_count)
    for i = scan.interact_index, stop - 1 do
        if pause_scan(s, scan, "interact_index", i) then return true end
        local pos = egg_button_position(g, g.invoke(scan.interacts, "GetValue", int_arg, i))
        if pos then
            local x, y, z = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
            for _, point in ipairs(scan.egg_nests) do
                local id, nx, ny, nz, event_id = table.unpack(point)
                if targets.distance(x, y, z, nx, ny, nz, 1) then
                    if scan.nests[id] then scan.nests[id], scan.matches[id] = nil, nil end
                    if scan.egg and not scan.nest_eggs[id] and not scan.matches[id] then
                        local finished, confirming = M.nest_reward_state(s, event_id)
                        if not finished and not confirming and not s.collected_nests[event_id] then
                            -- Event rewards can have worldMapId 0. Use the known nest ID for the marker.
                            scan.matches[id] = {kind = "egg", pos = pos, x = x, y = y, z = z, event_id = event_id}
                        end
                    end
                    break
                end
            end
        end
    end
    scan.interact_index = stop
    return stop < scan.interact_count
end

local function remember_fixed(s, scan, id, kind, x, y, z)
    local pos = s.fixed_positions[id]
    if not pos then
        pos = s.g.new(s.vector, single3, x, y, z)
        s.fixed_positions[id] = pos
    end
    local target = {kind = kind, pos = pos, x = x, y = y, z = z}
    if kind == "egg" then
        target.spawner_id = egg_filter.fixed_spawner_id(id)
    end
    scan.matches[id] = target
    return target
end

local function publish_waiting_nest(root, original, id, target, reason)
    -- Mirror newly found nests just as we mirror removals. The display can be
    -- partway through a much longer scan of chests, playables and enemy groups.
    if not root.units[id] and not (root.nest_eggs and root.units[root.nest_eggs[id]]) then
        if root.units == original then root.units = copy_units(original) end
        root.units[id] = target
    end
    local scan = root.scan
    if scan and scan.nest_reasons and scan.nest_reasons[id] and not scan.matches[id] and not scan.nest_eggs[id] then
        scan.matches[id], scan.nests[id], scan.nest_reasons[id] = target, target, reason
    end
end

local function finish_scan(s, scan)
    if scan.nest_reasons then
        local root = s.marker_scene
        local original = root and root.units
        for id in pairs(scan.nest_reasons) do
            local target = scan.matches[id]
            -- Pickup confirmation is shared and can arrive after this scan
            -- checked the event but before it finishes the remaining batches.
            if target and target.event_id and s.collected_nests[target.event_id] then
                scan.matches[id], scan.nests[id], scan.nest_reasons[id] = nil, nil, "已确认收蛋"
            elseif scan.nest_eggs[id] or (target and target.kind == "egg") then
                scan.nest_reasons[id] = "已有蛋"
            end
            if root then
                if scan.nests[id] then
                    publish_waiting_nest(root, original, id, scan.nests[id], scan.nest_reasons[id])
                else
                    remove_nest(root, id, true)
                end
            end
        end
    end
    local has_special = false
    if not scan.gather and scan.special_kibo and scan.service then
        local cache = {unit_dict = scan.unit_dict, pcm = scan.pcm}
        for id, target in pairs(scan.matches) do
            if target.kind == "special_kibo" then
                local ok, valid, live_pos = pcall(special_still_valid, s, scan.service, id, target, cache)
                if ok and valid == false then
                    scan.matches[id] = nil
                else
                    has_special = true
                    if ok and live_pos then
                        scan.matches[id] = make_special_match(s.g, target.mythical, target.slot, target.entity_id,
                                                              target.from_live, live_pos)
                    end
                end
            end
        end
        if s.caught_specials and next(s.caught_specials) then
            local g = s.g
            for id in pairs(s.caught_specials) do
                local ok_r, rec = pcall(g.invoke, scan.service, "GetServerData", int_arg, id)
                if ok_r then
                    if not rec or g.get(rec, "mapId") ~= s.map_id or service_object_inactive(g, scan.service, id) then
                        M.observe_caught_special(s, id, nil, nil, nil)
                    else
                        local sync = g.get(rec, "_syncData")
                        local ok_v, rem = false, nil
                        if is_enemy_group_sync(sync) then ok_v, rem = pcall(g.invoke, sync, "get_VisibleEnemies", none) end
                        M.observe_caught_special(s, id, rec, sync, ok_v and rem or nil)
                    end
                end
            end
        end
    end
    if not s.marker_scene and not scan.gather then
        local ids = {}
        for id, target in pairs(scan.matches) do
            if scan.removed and scan.removed[id] == target.kind then
                scan.matches[id] = nil
            elseif (target.kind == "chest" or target.kind == "mimic" or target.kind == "egg" or target.kind == "star" or target.kind == "wumi")
                and not target.event_id then
                ids[#ids + 1] = id
            end
        end
        s.pickup_ids = ids
        if (s.pickup_index or 1) > #ids then s.pickup_index = 1 end
    end
    s.units, s.nest_eggs, s.scan = scan.matches, scan.nest_eggs, nil
    if not scan.gather then s.has_special_kibo = has_special end
    s.scan_generation = (s.scan_generation or 0) + 1
    return scan
end

local function row_uniform_scale(g, row)
    local ok_sc, sc = pcall(g.invoke, row, "get_Scale", none)
    if not ok_sc or not sc then return nil end
    local ok_x, sx = pcall(g.get, sc, "x")
    local ok_y, sy = pcall(g.get, sc, "y")
    local ok_z, sz = pcall(g.get, sc, "z")
    local scale = 0
    if ok_x and type(sx) == "number" and sx > scale then scale = sx end
    if ok_y and type(sy) == "number" and sy > scale then scale = sy end
    if ok_z and type(sz) == "number" and sz > scale then scale = sz end
    return scale > 0 and scale or nil
end

local function boss_group_alive(g, service, id)
    local ok_sd, sd = pcall(g.invoke, service, "GetServerData", int_arg, id)
    if not ok_sd or not sd then return true end
    if g.get(sd, "complete") == true then return false end
    local ok_sync, sync = pcall(g.get, sd, "_syncData")
    if ok_sync and sync then
        local ok_vis, vis = pcall(g.invoke, sync, "get_VisibleEnemies", none)
        if ok_vis and vis then
            local ok_vc, vcnt = pcall(g.invoke, vis, "get_Count", none)
            if ok_vc and type(vcnt) == "number" and vcnt <= 0 then return false end
        end
    end
    return true
end

local function scan_boss_exclude_ranges(s, scan)
    local g = s.g
    if s.enemy_group_table == nil then
        local ok_eg, eg_tbl = pcall(function() return g.find and g.find("Azur.Gameplay.Table", "TDWorldEnemyGroupTable") end)
        s.enemy_group_table = (ok_eg and eg_tbl) or false
    end
    local eg_tbl = s.enemy_group_table or nil
    local limit = math.min(scan.boss_index + 64, scan.boss_count)
    for i = scan.boss_index, limit - 1 do
        if pause_scan(s, scan, "boss_index", i) then return true end
        local id = g.invoke(scan.boss_ids, "get_Item", int_arg, i)
        if gather_available(g, scan.service, id) and boss_group_alive(g, scan.service, id) then
            local row = fixed_object_row(s, id)
            if row then
                local radius
                local ok_eid, eid = pcall(g.invoke, row, "get_expandId", none)
                if eg_tbl and ok_eid and type(eid) == "number" and eid > 0 then
                    local ok_eg, eg = pcall(g.invoke, eg_tbl, "GetData", int_arg, eid)
                    if ok_eg and eg then
                        local ok_dr, dr = pcall(g.invoke, eg, "get_domainRange", none)
                        if ok_dr and type(dr) == "number" and dr > 0 then radius = dr end
                    end
                end
                if not radius then
                    local ok_sp, sp = pcall(g.invoke, row, "get_spawnerId", none)
                    if ok_sp and sp == boss_spawner_id then radius = 20 end
                end
                if radius and radius > 0 then
                    local ok_p, pos = pcall(g.invoke, row, "get_Position", none)
                    if ok_p and pos then
                        local cx, cy, cz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
                        if type(cx) == "number" and type(cy) == "number" and type(cz) == "number" then
                            s.exclude_ranges = s.exclude_ranges or {}
                            s.exclude_ranges[#s.exclude_ranges + 1] = {
                                cx = cx, cy = cy, cz = cz,
                                r2 = radius * radius, height = boss_exclude_height
                            }
                        end
                    end
                end
            end
        end
    end
    scan.boss_index = limit
    return limit < scan.boss_count
end

local function scan_gather_points(s, scan)
    if scan.boss_ids and scan.boss_index < scan.boss_count then
        if scan_boss_exclude_ranges(s, scan) then return end
    end
    local g = s.g
    local unreachable_ids = unreachable_set(s)
    local cooldown_cache = gather_cooldown_cache(s)
    local now_unix = cooldown_cache and object_cache.unix_now(s) or 0
    local limit = math.min(scan.index + 64, scan.count)
    for i = scan.index, limit - 1 do
        if pause_scan(s, scan, "index", i) then return end
        local id = g.invoke(scan.ids, "get_Item", int_arg, i)
        if not (unreachable_ids and unreachable_ids[id] == true) then
            local row = fixed_object_row(s, id)
            local in_playable_area = true
            if row then
                local ok_area, area = pcall(g.invoke, row, "get_AreaId", none)
                if ok_area and type(area) == "number" and area < 0 then in_playable_area = false end
            end
            local spawner_id = in_playable_area and row and g.invoke(row, "get_spawnerId", none)
            local resource = targets.gather_resource(spawner_id)
            local pos = resource and gather_available(g, scan.service, id)
                and not gather_record_complete(g, scan.service, id) and g.invoke(row, "get_Position", none)
            if pos then
                local x, y, z = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
                local excluded = (s.excluded_gathers and s.excluded_gathers[id] == true)
                    or point_in_exclude_range(s, x, y, z)
                local unit = gather_unit(s, id)
                if unit and g.invoke(unit, "IsAlive", none) == true and not locally_collected(s, unit) then
                    excluded = false
                    if cooldown_cache then
                        pcall(object_cache.forget_gather_cooldown, cooldown_cache, id)
                    end
                elseif not excluded then
                    if cooldown_cache and object_cache.is_gather_cooled(cooldown_cache, id, now_unix) then
                        excluded = true
                    elseif unit then
                        excluded = gather_aoi_excluded(s, unit)
                    elseif world_map_missing_or_filtered(s, id) then
                        excluded = true
                    end
                end
                if not excluded then
                    scan.matches[id] = {kind = "gather", category = resource.category,
                        interact_id = resource.interact_id, spawner_id = spawner_id,
                        scale = row_uniform_scale(g, row),
                        x = x, y = y, z = z}
                end
            end
        end
    end
    scan.index = limit
    if limit == scan.count then
        if cooldown_cache and cooldown_cache.dirty then
            pcall(object_cache.flush_gather_cooldown, cooldown_cache, now_unix)
        end
        -- Keep all categories in the snapshot so changing the tracked resource
        -- can immediately include a different category in the route.
        s.gather_points = scan.matches
        return finish_scan(s, scan)
    end
end

local function spawner_is_star(s, spawner_id)
    if spawner_id == star_spawner_id then return true end
    if type(spawner_id) ~= "number" or spawner_id <= 0 then return false end
    local known_kind = targets.kind(spawner_id)
    if known_kind == "star" then return true end
    if known_kind ~= nil then return false end
    s.star_spawner_cache = s.star_spawner_cache or {}
    local cached = s.star_spawner_cache[spawner_id]
    if cached ~= nil then return cached end
    local g = s.g
    if s.spawner_table == nil then
        s.spawner_table = g.find("Azur.Gameplay.Table", "TDWorldSpawnerTable") or false
    end
    local is_star = false
    if s.spawner_table then
        local ok_r, row = pcall(g.invoke, s.spawner_table, "GetData", int_arg, spawner_id)
        if ok_r and row then
            local ok_t, stype = pcall(g.invoke, row, "get_type", none)
            if ok_t and stype == explore_spawner_type then is_star = true end
        end
    end
    s.star_spawner_cache[spawner_id] = is_star
    return is_star
end

local function scan_dynamic_explore_step(s, scan)
    local dyn_types = scan.dynamic_explore_types
    if not dyn_types then return false end
    local entry = dyn_types[scan.dyn_type_index or 1]
    if not entry then return false end
    local g = s.g
    local kind = entry.kind
    local idx = scan.dyn_item_index or 0
    local limit = math.min(idx + 24, entry.count)
    s.vector = s.vector or g.find("UnityEngine", "Vector3")
    for i = idx, limit - 1 do
        if pause_scan(s, scan, "dyn_item_index", i) then return true end
        local id = g.invoke(entry.ids, "get_Item", int_arg, i)
        if type(id) == "number" and id > 0 and not scan.matches[id] then
            local row = fixed_object_row(s, id)
            if row then
                local ok_story, is_story = pcall(g.invoke, row, "get_isstory", none)
                local ok_area, area = pcall(g.invoke, row, "get_AreaId", none)
                local story_ok = (not ok_story) or is_story == 0 or is_story == false
                local area_ok = (not ok_area) or type(area) ~= "number" or area >= 0
                if story_ok and area_ok then
                    local ok_sp, sp = pcall(g.invoke, row, "get_spawnerId", none)
                    sp = ok_sp and tonumber(sp) or 0
                    local kind_ok = (kind == "wumi") or spawner_is_star(s, sp)
                    if kind_ok and show_map_object(g, scan, id, kind) then
                        local ok_pos, pos = pcall(g.invoke, row, "get_Position", none)
                        if ok_pos and pos then
                            local target = remember_fixed(s, scan, id, kind,
                                g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"))
                            if sp > 0 then target.spawner_id = sp end
                        end
                    end
                end
            end
        end
    end
    if limit >= entry.count then
        scan.dyn_type_index = (scan.dyn_type_index or 1) + 1
        scan.dyn_item_index = 0
    else
        scan.dyn_item_index = limit
    end
    return true
end

function M.scan_step(s)
    local scan, g = s.scan, s.g
    if scan.gather then return scan_gather_points(s, scan) end
    local group = scan.groups[scan.group_index]
    if group then
        local points, kind = group.points, group.kind
        local limit = math.min(scan.point_index + (kind == "egg_nest" and 1 or 19), #points)
        s.vector = s.vector or g.find("UnityEngine", "Vector3")
        for i = scan.point_index, limit do
            if pause_scan(s, scan, "point_index", i) then return end
            local id, x, y, z, source_id, detail, clear_enemies = table.unpack(points[i])
            local nest = kind == "egg_nest"
            local show, started, nest_phase, gate_phase, nest_state
            if nest then
                local reason
                show, started, nest_phase, reason, nest_state = M.nest_eligible(s, source_id, detail)
                if nest_state == "pending" then reason = "待核实 · " .. reason end
                if scan.nest_reasons then scan.nest_reasons[id] = reason or (started and "进行中" or "可触发") end
            else
                show, gate_phase = show_fixed_object(g, scan, id, kind, source_id)
            end
            if show then
                local target = remember_fixed(s, scan, id, kind, x, y, z)
                if nest then
                    target.event_id, target.nest_rules, target.nest_started = source_id, detail, started
                    target.nest_phase = nest_phase
                    target.nest_pending = nest_state == "pending" or nil
                    scan.nests[id] = target
                elseif kind == "portal" and (not clear_enemies or gate_phase == gate_pet_puzzle) then
                    -- The second physical gate shares the same playable state.
                    local second_id = (source_id << 32) + 2
                    remember_fixed(s, scan, second_id, kind, table.unpack(detail))
                end
            end
        end
        if limit == #points then
            scan.group_index, scan.point_index = scan.group_index + 1, 1
        else
            scan.point_index = limit + 1
        end
        return
    end
    if scan_dynamic_explore_step(s, scan) then return end
    if scan.j < scan.num_ids then
        local limit = math.min(scan.j + 24, scan.num_ids)
        for i = scan.j, limit - 1 do
            if pause_scan(s, scan, "j", i) then return end
            local id = g.invoke(scan.ids, "GetValue", int_arg, i)
            local data = g.invoke(scan.service, "GetDynamicData", int_arg, id)
            if data and g.get(data, "mapId") == s.map_id then
                local kind, chest_type, sp
                if scan.world_objects then
                    sp = g.get(data, "spawnerId")
                    kind, chest_type = targets.kind(sp)
                end
                if kind then
                    scan.listed[id] = remember(g, scan, id, kind, chest_type, g.get(data, "pos"), nil, sp)
                elseif scan.special_kibo then
                    local ok, err = pcall(add_dynamic_special_kibo, s, scan, id, data)
                    if not ok then scan.special_kibo_error = err end
                end
            end
        end
        scan.j = limit
        return
    end
    local limit = math.min(scan.i + 40, scan.count)
    for i = scan.i, limit - 1 do
        if pause_scan(s, scan, "i", i) then return end
        local unit = g.invoke(scan.array, "GetValue", int_arg, i)
        if unit then
            local sp = g.invoke(unit, "get_SpawnerId", {})
            local kind, chest_type = targets.kind(sp)
            if kind and not g.invoke(unit, "IsDispose", {}) then
                local id = g.invoke(unit, "get_WorldMapId", {})
                if not scan.listed[id] then
                    remember(g, scan, id, kind, chest_type, g.invoke(unit, "GetCurrentPos", {}), unit, sp)
                end
            elseif not kind and scan.special_kibo and tostring(unit) == world_enemy_group_class
                and not g.invoke(unit, "IsDispose", none) then
                pcall(check_enemy_group_unit, s, scan, unit)
            end
        end
    end
    scan.i = limit
    if limit == scan.count then
        if s.frame and s.frame.expired() then return end
        if scan_nest_pickups(s, scan) then return end
        if scan.special_records_pending or scan.special_records then
            local ok, more = pcall(scan_special_records, s, scan)
            if ok and more then return end
            if not ok then scan.special_kibo_error = more end
            scan.special_records_pending, scan.special_records = nil, nil
        end
        if scan.special_kibo and not scan.live_specials_done then
            if s.frame and s.frame.expired() then return end
            scan.live_specials_done = true
            pcall(apply_live_monster_specials, s, scan)
        end
        if scan.playables then
            if s.frame and s.frame.expired() then return end
            local ok, more = pcall(playable_chests.step, g, scan.playables, scan.matches)
            if ok and more then return end
        end
        if scan.cache and M.map_id(s) == s.map_id and g.get(scan.service, "m_ScenePrepared") == true
            and object_cache.open(s) == scan.cache then
            object_cache.remember(scan.cache, scan.known)
        end
        return finish_scan(s, scan)
    end
end

-- ===== 采集点位只读导出（供离线分析、重写采集路线） =====
-- 扫描当前地图全部资源对象（EWorldObjectType=12），把每个点位的基础信息、坐标与状态
-- 写入 state/points-<map_id>.json。与采集扫描共用同一套坐标来源（TDWorldmapTable）。
-- 分帧执行（每帧最多 16 个点），同地图导出一次；切图后自动导出新地图。
local gather_point_export = nil
local point_export_batch = 16
local point_export_map_names = {
    [100] = "新芽山谷",
    [101] = "弗利斯城邦",
    [200] = "夏露露村",
}

local function export_json_string(v)
    v = tostring(v or "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("[\r\n\t]", " ")
    return '"' .. v .. '"'
end

local function export_json_num(v, fmt)
    if type(v) ~= "number" then return "null" end
    if fmt then return string.format(fmt, v) end
    return tostring(v)
end

local function export_bool(v)
    return v and "true" or "false"
end

local function build_gather_point_record(s, st, id)
    local g = s.g
    local rec = {id = id, valid = false}
    local row = fixed_object_row(s, id)
    if not row then return rec end
    rec.valid = true
    local ok_sp, sp = pcall(g.invoke, row, "get_spawnerId", none)
    sp = ok_sp and tonumber(sp) or 0
    rec.sp = sp
    local res = sp > 0 and targets.gather_resource(sp) or nil
    rec.cat = res and res.category or ""
    rec.interact = res and (tonumber(res.interact_id) or 0) or 0
    local nm = st.catalog and st.catalog.spawner_name(sp) or nil
    rec.name = nm or ""
    local ok_pos, pos = pcall(g.invoke, row, "get_Position", none)
    if ok_pos and pos then
        rec.x = tonumber(g.get(pos, "x"))
        rec.y = tonumber(g.get(pos, "y"))
        rec.z = tonumber(g.get(pos, "z"))
    end
    local ok_area, area = pcall(g.invoke, row, "get_AreaId", none)
    if ok_area and type(area) == "number" then
        rec.area = area
        rec.playable = area >= 0
    else
        rec.area = -999
        rec.playable = true
    end
    local ok_state, state = pcall(g.invoke, st.service, "GetObjectCompleteState", int_arg, id)
    rec.state = (ok_state and type(state) == "number") and state or -1
    local ok_active, active = pcall(g.invoke, st.service, "IsObjectActive", int_arg, id)
    rec.active = ok_active and active == true
    local ok_complete, complete = pcall(g.invoke, st.service, "IsObjectComplete", int_arg, id)
    rec.complete = ok_complete and complete == true
    local ok_record, record_complete = pcall(gather_record_complete, g, st.service, id)
    rec.record_complete = ok_record and record_complete == true
    local cooled = false
    if st.cooldown then
        local ok_c, c = pcall(object_cache.is_gather_cooled, st.cooldown, id, st.now_unix)
        cooled = ok_c and c == true
    end
    rec.cooled = cooled
    rec.unreachable = st.unreachable ~= nil and st.unreachable[id] == true
    rec.excluded = (s.excluded_gathers and s.excluded_gathers[id] == true)
        or (rec.x and rec.y and rec.z and point_in_exclude_range(s, rec.x, rec.y, rec.z)) or false
    local ok_unit, unit = pcall(gather_unit, s, id)
    unit = ok_unit and unit or nil
    rec.has_unit = unit ~= nil
    local unit_alive = false
    if unit then
        local ok_alive, alive = pcall(g.invoke, unit, "IsAlive", none)
        unit_alive = ok_alive and alive == true
    end
    rec.unit_alive = unit_alive
    local ok_lc, lc = pcall(locally_collected, s, unit)
    rec.locally_collected = ok_lc and lc == true
    return rec
end

local function gather_point_record_json(r)
    if not r.valid then
        return '{"id":' .. export_json_num(r.id) .. ',"valid":false}'
    end
    return '{"id":' .. export_json_num(r.id)
        .. ',"sp":' .. export_json_num(r.sp)
        .. ',"name":' .. export_json_string(r.name)
        .. ',"category":' .. export_json_string(r.cat)
        .. ',"interact":' .. export_json_num(r.interact)
        .. ',"x":' .. export_json_num(r.x, "%.3f")
        .. ',"y":' .. export_json_num(r.y, "%.3f")
        .. ',"z":' .. export_json_num(r.z, "%.3f")
        .. ',"area":' .. export_json_num(r.area)
        .. ',"playable":' .. export_bool(r.playable)
        .. ',"state":' .. export_json_num(r.state)
        .. ',"active":' .. export_bool(r.active)
        .. ',"complete":' .. export_bool(r.complete)
        .. ',"record_complete":' .. export_bool(r.record_complete)
        .. ',"cooled":' .. export_bool(r.cooled)
        .. ',"unreachable":' .. export_bool(r.unreachable)
        .. ',"excluded":' .. export_bool(r.excluded)
        .. ',"has_unit":' .. export_bool(r.has_unit)
        .. ',"unit_alive":' .. export_bool(r.unit_alive)
        .. ',"locally_collected":' .. export_bool(r.locally_collected)
        .. '}'
end

local spawners_catalog_exported = false

local function build_spawner_catalog_json(catalog)
    if not catalog then return nil, 0 end
    local spawners = targets.gather_spawners()
    local ids = {}
    for sp in pairs(spawners) do ids[#ids + 1] = sp end
    table.sort(ids)
    local parts = {}
    for i, sp in ipairs(ids) do
        local res = spawners[sp]
        parts[i] = '{"sp":' .. sp
            .. ',"name":' .. export_json_string(catalog.spawner_name(sp) or "")
            .. ',"category":' .. export_json_string(res.category or "")
            .. ',"interact":' .. export_json_num(tonumber(res.interact_id) or 0)
            .. '}'
    end
    return '{"schema":1,"count":' .. #ids .. ',"spawners":[' .. table.concat(parts, ",") .. ']}', #ids
end

function M.export_gather_points_step(scene, ctx)
    if not scene or not scene.map_id or not scene.g then return false end
    local s = scene.collection
    if not s then return false end
    local map_id = scene.map_id
    if gather_point_export and gather_point_export.map_id ~= map_id then
        gather_point_export = nil
    end
    local st = gather_point_export
    if st and st.done then return true end
    local g = s.g

    if not st then
        local ok_cat, catalog = pcall(require, "gather_catalog")
        if ok_cat and catalog and not catalog.ready() then
            pcall(catalog.ensure_names, scene)
            if not catalog.ready() then return false end
        end
        if not spawners_catalog_exported and ok_cat and catalog and catalog.ready() then
            local sp_json, sp_count = build_spawner_catalog_json(catalog)
            if sp_json and pcall(ctx.write_state, "spawners.json", sp_json) then
                spawners_catalog_exported = true
                ctx.log(("点位坐标导出 · 已写出 %d 个采集物类型名称 → state/spawners.json"):format(sp_count))
            end
        end
        local ok_service, service = pcall(function()
            return g.get(g.invoke(scene.world, "get_service", none), "map")
        end)
        if not ok_service or not service or g.get(service, "m_ScenePrepared") ~= true then return false end
        local ok_ids, ids = pcall(g.invoke, service, "GetObjectsIdByType", object_type_arg, resource_type)
        if not ok_ids or not ids then return false end
        local ok_count, count = pcall(g.invoke, ids, "get_Count", none)
        if not ok_count or type(count) ~= "number" or count <= 0 then return false end
        if not s.exclude_ranges then s.exclude_ranges = read_exclude_ranges(s) end
        st = {
            map_id = map_id,
            map_name = point_export_map_names[map_id] or ("地图 " .. tostring(map_id)),
            service = service, ids = ids, count = count, index = 0, items = {},
            catalog = ok_cat and catalog or nil,
            cooldown = gather_cooldown_cache(s),
            unreachable = unreachable_set(s),
            now_unix = object_cache.unix_now(s),
        }
        gather_point_export = st
        ctx.log(("点位坐标导出 · 开始扫描 %s（%d 个资源对象）"):format(st.map_name, count))
    end

    local limit = math.min(st.index + point_export_batch, st.count)
    for i = st.index, limit - 1 do
        local ok_id, id = pcall(g.invoke, st.ids, "get_Item", int_arg, i)
        if ok_id and type(id) == "number" then
            local ok_rec, rec = pcall(build_gather_point_record, s, st, id)
            if ok_rec and rec then st.items[#st.items + 1] = rec end
        end
    end
    st.index = limit
    if st.index < st.count then return false end

    table.sort(st.items, function(a, b) return (a.id or 0) < (b.id or 0) end)
    local rows = {}
    for i, rec in ipairs(st.items) do rows[i] = gather_point_record_json(rec) end
    local json = ('{"schema":1,"map_id":%d,"map_name":%s,"exported_at":%d,"count":%d,"points":[%s]}'):format(
        st.map_id, export_json_string(st.map_name), math.floor(st.now_unix or 0), #st.items, table.concat(rows, ","))
    local ok_write, err = pcall(ctx.write_state, ("points-%d.json"):format(st.map_id), json)
    if not ok_write then
        st.done = true
        ctx.log("点位坐标导出失败 · " .. tostring(err))
        return true
    end
    st.total = #st.items
    st.done = true
    st.items = nil
    ctx.log(("点位坐标已导出 · %s · 共 %d 个资源点 → state/points-%d.json"):format(st.map_name, st.total, st.map_id))
    return true
end

return M
