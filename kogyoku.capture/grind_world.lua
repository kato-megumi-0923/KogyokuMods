-- grind_world.lua
-- 一键刷怪（grind）与 Alt+右键快捷击杀所需的最小化大世界 C# 反射场景封装（从 kogyoku.world 抽离，无宝箱/蛋/HUD标记依赖）。

local targets = require("grind_targets")
local M = {}

local none = {}
local int_arg = {"System.Int32"}
local str_arg = {"System.String"}
local single3 = {"System.Single", "System.Single", "System.Single"}
local camp_monster, camp_monster2 = 1, 7
local caught_special_hold = 600
local live_monster_limit = 64
local enemy_group_sync = "Azur.Gameplay.World.Service.Map.EnemyGroupSync"
local random_enemy_group_sync = "Azur.Gameplay.World.Service.Map.RandomEnemyGroupSync"
local entity_handle_class = "Lens.Gameplay.Modules.BigWorld.EntityHandle"
-- Weekly Mythical Kibo map objects: 星云伊欧 in 新芽山谷, 绒心布里尼 in 弗利斯城邦.
local mythical_kibo_objects = {[100] = 200940, [101] = 200281}

function M.new(g)
    local world = assert(g.find("Lens.Gameplay.Modules.Azur", "AzurWorld"), "找不到大世界接口")
    local unit_type = assert(g.find("Azur.Gameplay.Units.World", "WorldUnit"), "找不到世界物件类型")
    return {
        world = world,
        g = g,
        array = g.find("System", "Array"),
        unit_type = g.reflection_type(unit_type),
        units = {},
        caught_specials = {},
    }
end

function M.map_id(s)
    if not s or not s.g or not s.world then return nil end
    local instance = s.g.invoke(s.world, "get_Instance", none)
    return instance and s.g.invoke(instance, "get_CurWorldId", none)
end

function M.map_unit(s, id)
    local g = s.g
    local manager = g.invoke(s.world, "get_WorldMapMgr", none)
    local units = manager and g.get(manager, "m_AllWorldMapUnits")
    local unit = units and g.invoke(units, "ContainsKey", int_arg, id) and g.invoke(units, "get_Item", int_arg, id)
    return unit and not g.invoke(unit, "IsDispose", none) and unit or nil
end

function M.player(s)
    local g = s.g
    local pm = g.invoke(s.world, "get_playerMgr", none)
    local player = pm and g.invoke(pm, "get_myPlayerData", none)
    if player then
        return g.invoke(player, "get_mainControlPosition", none), g.invoke(player, "get_isMountMainControl", none)
    end
end

function M.mode(s)
    local g = s.g
    s.ui = s.ui or assert(g.find("Azur.Gameplay.UI", "UIManager"))
    local story = g.invoke(s.world, "get_StoryMgr", none)
    if story and g.invoke(story, "get_IsPlaying", none) then return "story" end
    if g.invoke(s.ui, "IsPageOpeningOrOpened", str_arg, "pageBigMap") then
        return g.invoke(s.ui, "IsPageShowed", str_arg, "pageBigMap") and "map" or "hidden"
    end
    if g.invoke(s.ui, "IsPageShowed", str_arg, "pageMainCity") then return "world" end
    return "hidden"
end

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
    if not pos or not targets.distance(g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"),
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

local function is_special_type(value)
    return type(value) == "number" and value >= 1 and value <= 5
end

local function is_enemy_group_sync(sync)
    if not sync then return false, false end
    local class = tostring(sync)
    return class == enemy_group_sync or class == random_enemy_group_sync, class == random_enemy_group_sync
end

local function now_sec(s)
    local g = s and s.g
    if not g or not g.find then return nil end
    if s.time_class == nil then s.time_class = g.find("UnityEngine", "Time") or false end
    if not s.time_class then return nil end
    local ok, t = pcall(g.invoke, s.time_class, "get_realtimeSinceStartup", none)
    return ok and type(t) == "number" and t or nil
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
        random_group_id = is_random and num("RandomEnemyGroupId") or nil,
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

function M.clear_special_marker(_s, _id)
    -- 仅用于与 kibo_actions 接口兼容，capture 不绘制大世界 HUD 标记。
end

function M.note_special_caught(s, id, slot, entity_id)
    if not s or not id then return end
    local root = s.marker_scene or s
    if id == mythical_kibo_objects[root.map_id] then return end
    local fp
    local g = root.g
    if g and g.invoke and root.world then
        local ok_svc, svc = pcall(g.invoke, root.world, "get_service", none)
        local service = ok_svc and svc and g.get(svc, "map") or nil
        if service then
            local ok_r, rec = pcall(g.invoke, service, "GetServerData", int_arg, id)
            local sync = ok_r and rec and g.get(rec, "_syncData") or nil
            if sync then fp = read_special_fingerprint(g, sync) end
        end
    end
    root.caught_specials = root.caught_specials or {}
    root.caught_specials[id] = {slot = slot, entity_id = entity_id, fp = fp, at = now_sec(root)}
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
                            z = pos and g.get(pos, "z") or nil,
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
                    z = pos and g.get(pos, "z") or nil,
                }
            end
        end
    end
    return wanted, live_special, wanted_dead, wanted_caught, wanted_eid
end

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
                                                x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z"),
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

function M.note_special_seen(s, id, slot, _x, _y, _z, entity_id)
    if not s or type(id) ~= "number" or id <= 0 then return end
    local root = s.marker_scene or s
    if id == mythical_kibo_objects[root.map_id] then return end
    clear_caught_if_new_entity(root, id, slot, entity_id)
    if entity_caught(root, entity_id) then
        M.note_special_caught(root, id, slot, entity_id)
    end
end

function M.sync_special_kibo(s, specials, _checked)
    if not s then return end
    local root = s.marker_scene or s
    for _, sp in ipairs(specials or {}) do
        if sp.id then
            clear_caught_if_new_entity(root, sp.id, sp.slot, sp.entity_id)
        end
    end
end

return M
