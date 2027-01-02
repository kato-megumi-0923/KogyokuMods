local world = require("world")
local placement = require("collect_placement")
local targets = require("targets")
local M = {}
local none, int = {}, {"System.Int32"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}
local hit_interactions = {[67] = true, [320] = true, [8002] = true}
-- These configurations use SimpleCollectionAction (10016) and accept any player facing.
local simple_interactions = {[63] = true, [84] = true, [85] = true}
local tool_buttons = {[67] = true, [320] = true}
local attack_key_args = {"Lens.Framework.Managers.EInputKeyType", "System.Boolean"}
local attack_key = 38 -- EInputKeyType.EMainAttack
local move_axis_args = {"Lens.Framework.Managers.InputManager.EInputAxisType", "UnityEngine.Vector2"}
local move_axis = 1 -- EInputAxisType.EMainMoveMent
local idle_pause_args = {"Lens.Gameplay.Modules.BigWorld.IdleBehaviorSystem.PauseMask"}
local collect_idle_pause = 1 << 30 -- Separate from the client's own pause flags.
local damage_record_args = {"Lens.Gameplay.Modules.BigWorld.DamageRecord"}
local set_damage_args = {"UnityEngine.Vector3", "System.Int32", "System.Int32", "System.Int32",
                         "Protocal.Cs.WorldObjInteractType"}
local reflect_field_args = {"System.String"}
local reflect_set_args = {"System.Object", "System.Object"}
local interact_collect_tool = 1 -- Protocal.Cs.WorldObjInteractType.InteractCollectTool
local damage_melee_physical = 1 -- Lens.Gameplay.Modules.BigWorld.EDamageType.MeleePhysical
local max_tool_hits, max_elemental_hits = 12, 4
local tool_direct_range, direct_range_tolerance = 4, 0.5

local function run_game_lua(scene, source, name)
    local g = scene.g
    if not scene.collect_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        scene.collect_env = assert(g.get(g.invoke(manager, "get_PlayerManager", none), "luaEnv"))
    end
    local values = g.invoke(scene.collect_env, "DoString", script_args, source, name, nil)
    return g.invoke(values, "GetValue", int, 0), values
end

local reward_and_levelup_pages = {
    "pageGetPetEgg",
    "pageHeroFavorabilityLevelUp",
    "pagePlayerLevelUp",
    "PageHomeLevelUp",
    "pageSystemUnlock",
}

local egg_reward_queue_lua = [=[
local ok_cs, cs_queued = pcall(function()
    if C_RewardMgr and type(C_RewardMgr.HasMorePetEgg) == "function" and C_RewardMgr.HasMorePetEgg() == true then
        return true
    end
    local inst = AzurWorldInstance
    if inst and type(inst.GetType) == "function" then
        local rm_field = inst:GetType():GetField("<RewardManager>k__BackingField", 62)
        local rm = rm_field and rm_field:GetValue(inst)
        if rm and type(rm.GetType) == "function" then
            local rmt = rm:GetType()
            local qf = rmt:GetField("m_queue", 62)
            local q = qf and qf:GetValue(rm)
            local lf = q and type(q.GetType) == "function" and q:GetType():GetField("list", 62)
            local list = lf and lf:GetValue(q)
            if list and type(list.Count) == "number" and list.Count > 0 then return true end
            local tf = rmt:GetField("m_rewardDelayTimer", 62)
            local timer = tf and tf:GetValue(rm)
            if type(timer) == "number" and timer > 0 then return true end
        end
    end
    local uim = CS and CS.Azur and CS.Azur.Gameplay and CS.Azur.Gameplay.UI and CS.Azur.Gameplay.UI.UIManager
    local uimt = uim and uim.UnderlyingSystemType
    if uimt and type(uimt.GetField) == "function" then
        local pqf = uimt:GetField("<priorityQueueMiddleware>k__BackingField", 62)
        local pq = pqf and pqf:GetValue(nil)
        local pqp_f = pq and type(pq.GetType) == "function" and pq:GetType():GetField("priorityQueuePage", 62)
        local pqp = pqp_f and pqp_f:GetValue(pq)
        local pq_lf = pqp and type(pqp.GetType) == "function" and pqp:GetType():GetField("queue", 62)
        local pql = pq_lf and pq_lf:GetValue(pqp)
        if pql and type(pql.Count) == "number" and pql.Count > 0 then return true end
    end
    return false
end)
if ok_cs and cs_queued == true then return true end
if type(L_RewardManager) == "table" and type(L_RewardManager.queue) == "table" then
    local q = L_RewardManager.queue
    local len = (type(q.getLength) == "function" and q:getLength())
        or (type(q.list) == "table" and #q.list) or 0
    if type(len) == "number" and len > 0 then return true end
end
return false
]=]

function M.has_pending_egg_reward(scene)
    local g = scene.g
    local ui = scene.ui or g.find("Azur.Gameplay.UI", "UIManager")
    if ui then
        for _, pname in ipairs(reward_and_levelup_pages) do
            local ok_s, showed = pcall(g.invoke, ui, "IsPageShowed", {"System.String"}, pname)
            if ok_s and showed == true then return true end
            local ok_o, opened = pcall(g.invoke, ui, "IsPageOpeningOrOpened", {"System.String"}, pname)
            if ok_o and opened == true then return true end
        end
    end
    local ok, queued = pcall(run_game_lua, scene, egg_reward_queue_lua, "@Collectibles/egg-reward-queue")
    return ok and queued == true
end

function M.dismiss_reward(scene)
    local g = scene.g
    local ui = scene.ui or g.find("Azur.Gameplay.UI", "UIManager")
    for _, pname in ipairs(reward_and_levelup_pages) do
        local ok_s, showed = pcall(g.invoke, ui, "IsPageShowed", {"System.String"}, pname)
        if ok_s and showed == true then
            -- Use the page's own close callback so the character resumes cleanly.
            return run_game_lua(scene,
                string.format([=[if L_UI and L_UI.close then pcall(function() L_UI:close(%q) end) end; return true]=], pname),
                "@Collectibles/close-reward") == true
        end
    end
    return false
end

local egg_preflight = [[
local map_id = %d
if AzurWorldInstance.CurWorldId ~= map_id then return "map_changed" end
local player = AzurWorld.playerMgr.myPlayerData
if player.isMountMainControl then return "mounted" end
if CS.Azur.Gameplay.World.EggTakeupProcessor.IsRunning then return "busy" end
local limit = L_GameConstTpl:getValue("PET_EGG_LIMITS")
-- Some clients omit this old constant. The original action still checks its
-- own constraints; a missing optional limit must not abort every pickup.
if type(limit) == "number" and limit > 0 and table.count(L_PetStore:getPetEggList()) >= limit then
    return "bag_full"
end
return "ready"
]]

local function player(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_playerMgr", none)
    return manager and g.invoke(manager, "get_myPlayerData", none)
end

function M.ready(scene)
    local g, data = scene.g, player(scene)
    if not data then return false, "等待角色" end
    if g.invoke(data, "get_isMountMainControl", none) then return false, "请先下坐骑" end
    if g.invoke(data, "GetIsReviveStatus", none) then return false, "等待角色复活" end
    return true
end

local function is_egg_busy(scene)
    local g = scene and scene.g
    if not g or not g.find then return false end
    local egg = g.find("Azur.Gameplay.World", "EggTakeupProcessor")
    if not egg then return false end
    local ok, running = pcall(g.invoke, egg, "get_IsRunning", none)
    return ok and running == true
end

function M.idle(scene)
    if is_egg_busy(scene) then return false end
    local data = player(scene)
    return data and scene.g.invoke(data, "GetIsIdle", none) == true
end

local function is_swimming(scene, data)
    if not data then return false end
    local ok, swimming = pcall(scene.g.invoke, data, "GetIsSwimming", none)
    return ok and swimming == true
end

function M.swimming(scene)
    return is_swimming(scene, player(scene))
end

-- Like swimming, wedged airborne/falling states leave HeroEntity.IsGroundMove() == true
-- while GetIsIdle() stays false; inspect CharacterMovement.isGrounded directly.
local function is_airborne(scene, data)
    if not data or is_swimming(scene, data) then return false end
    local g = scene.g
    local ok_m, mounted = pcall(g.invoke, data, "get_isMountMainControl", none)
    if ok_m and mounted == true then return false end
    if is_egg_busy(scene) then return false end
    local ok_c, control = pcall(g.invoke, data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local ok_e, entity = false, nil
    if ok_c and control then ok_e, entity = pcall(g.invoke, control, "get_entity", none) end
    if not ok_e or not entity then return false end
    local ok_gm, ground_move = pcall(g.invoke, entity, "IsGroundMove", none)
    if ok_gm and ground_move == false then return true end
    local ok_cm, cm = pcall(g.invoke, entity, "get_characterMovement", none)
    if ok_cm and cm then
        local ok_g, grounded = pcall(g.invoke, cm, "get_isGrounded", none)
        if ok_g and type(grounded) == "boolean" then return not grounded end
    end
    return false
end

function M.airborne(scene)
    return is_airborne(scene, player(scene))
end

function M.suppress_idle(scene)
    local g, data = scene.g, player(scene)
    local idle_class = g.find("Lens.Gameplay.Modules.BigWorld", "IdleBehaviorSystem")
    if not data or not idle_class then return end
    local handle = g.invoke(data, "get_playerEntity", none)
    local entity = handle and g.invoke(handle, "get_entity", none)
    local systems = entity and g.invoke(entity, "get_m_systemDict", none)
    local idle_type, type_args = g.reflection_type(idle_class), {"System.Type"}
    if not systems or not g.invoke(systems, "ContainsKey", type_args, idle_type) then return end
    local system = g.invoke(systems, "get_Item", type_args, idle_type)
    local version = g.invoke(system, "get_version", none)
    g.invoke(system, "SetPauseFlag", idle_pause_args, collect_idle_pause)
    return {
        personal_playing = function()
            return g.invoke(system, "get_version", none) == version and g.get(system, "m_playPersonalState") == 2
        end,
        release = function()
            if g.invoke(system, "get_version", none) == version then
                g.invoke(system, "ClearPauseFlag", idle_pause_args, collect_idle_pause)
            end
        end
    }
end

function M.leave_personal_idle(scene)
    local g, data = scene.g, player(scene)
    if not data or is_swimming(scene, data) or is_airborne(scene, data) then return false end
    local handle = g.invoke(data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local entity = handle and g.invoke(handle, "get_entity", none)
    if not entity or not g.invoke(entity, "IsGroundMove", none) then return false end
    local destination = placement.short_step_destination(scene)
    if not destination then return false end
    g.invoke(entity, "MoveToLocation", {"UnityEngine.Vector3", "System.Action", "System.Single"}, destination, nil, 1.5)
    return true
end

function M.interrupt_action(scene)
    if scene.in_battle or world.map_id(scene) ~= scene.map_id then return false end
    local g = scene.g
    local egg = g.find("Azur.Gameplay.World", "EggTakeupProcessor")
    if egg and g.invoke(egg, "get_IsRunning", none) then return false, "egg_busy" end
    local data = player(scene)
    if not data or is_swimming(scene, data) or is_airborne(scene, data) then return false end
    local control = g.invoke(data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local entity = control and g.invoke(control, "get_entity", none)
    if not entity then return false end
    local interrupted = false
    if pcall(g.invoke, entity, "StopSkill", none) then interrupted = true end
    if pcall(g.invoke, entity, "ForceStopAnim", none) then interrupted = true end
    return interrupted
end

function M.nudge(scene)
    local g = scene.g
    if scene.in_battle or world.map_id(scene) ~= scene.map_id then return end
    local input = scene.collect_input or g.find("Lens.Framework.Managers", "InputManager")
    if not input or g.invoke(input, "IsInputSystemForbid", none) or g.invoke(input, "IsForceDisable", none)
        or not g.invoke(input, "CheckCurrentInputMapHasAction", {"System.String"}, "MainMovement") then return end
    scene.collect_input = input
    local data = player(scene)
    if not data or is_swimming(scene, data) or is_airborne(scene, data) then return end
    local control = g.invoke(data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local entity = control and g.invoke(control, "get_entity", none)
    if not entity or not g.invoke(entity, "IsGroundMove", none) then return end

    local player_input = g.invoke(input, "get_PlayerInput", none)
    local input_actions = player_input and g.invoke(player_input, "get_actions", none)
    local action = input_actions and g.invoke(input_actions, "FindAction", {"System.String", "System.Boolean"},
        "MainInput/MainMovement", false)
    local axis = action and g.invoke(action, "ReadValueAsObject", none)
    if axis and (math.abs(g.get(axis, "x")) > 0.01 or math.abs(g.get(axis, "y")) > 0.01) then return end

    local vector = g.find("UnityEngine", "Vector2")
    local args = {"System.Single", "System.Single"}
    local neutral = g.new(vector, args, 0, 0)
    g.invoke(input, "OnUITriggerAxis", move_axis_args, move_axis, g.new(vector, args, 0, 0.5))
    return function()
        local value = neutral
        if action then
            local ok, physical = pcall(g.invoke, action, "ReadValueAsObject", none)
            if ok and physical then value = physical end
        end
        g.invoke(input, "OnUITriggerAxis", move_axis_args, move_axis, value)
    end
end

function M.complete(scene, id, target)
    local g = scene.g
    if target.kind == "gather" then return world.gather_complete(scene, id) end
    if target.event_id then
        local finished, confirming = world.nest_reward_state(scene, target.event_id)
        return finished and not confirming
    end
    if target.playable_object then
        return g.invoke(target.playable_object,
            target.legacy_playable and "get_Complete" or "get_StateComplete", none) == true
    end
    local service = g.get(g.invoke(scene.world, "get_service", none), "map")
    return service and g.invoke(service, "IsObjectComplete", int, id) == true
end

local function effective_interact_range(g, obj, interact_data)
    local ok_fld, field = pcall(g.get, obj, "m_WorldInteractField")
    if ok_fld and field then
        local ok_fr, field_range = pcall(g.get, field, "m_Range")
        if ok_fr and type(field_range) == "number" and field_range > 0 then
            return field_range
        end
    end
    return g.invoke(interact_data, "get_Range", none)
end

local function target_context(scene, id, target, snapshot)
    local g = scene.g
    -- This configuration has no collection button, including before it streams in.
    local info = {attack = target.kind == "gather" and target.interact_id == 8002}
    local event_pickup = target.event_id ~= nil
    if not id then return info end
    if not event_pickup and target.legacy_playable then
        info.entity_id = g.invoke(target.playable_object, "get_entityId", none)
        info.pos = g.invoke(target.playable_object, "GetWorldPosition", none)
    elseif not event_pickup then
        -- Reacquire normal map units after streaming, while preserving playable references.
        local unit = target.unit
        if not target.playable_object then
            unit = world.map_unit(scene, id)
        elseif unit and g.invoke(unit, "IsDispose", none) then
            unit = nil
        end
        if unit then
            info.unit = unit
            info.entity_id = g.invoke(unit, "TryGetEntityId", none)
            info.pos = g.invoke(unit, "GetCurrentPos", none)
        end
    end
    -- An event egg can expose the pickup button before it has a world-map ID.
    if not event_pickup and (not info.entity_id or info.entity_id <= 0) then return info end
    if snapshot and not event_pickup and target.kind == "gather" then
        if not snapshot.loaded then
            local manager, array, count = world.interactions(scene)
            local by_entity = {}
            for i = 0, (count or 0) - 1 do
                local obj = g.invoke(array, "GetValue", int, i)
                local config_id = g.invoke(obj, "GetConfigId", none)
                if (simple_interactions[config_id] or hit_interactions[config_id])
                    and g.invoke(obj, "get_IsEnabled", none) then
                    local has_button = g.invoke(obj, "get_HasUIButton", none)
                    if has_button or hit_interactions[config_id] then
                        local host = g.invoke(obj, "get_Host", none)
                        local entity = host and g.invoke(host, "GetWorldEntity", none)
                        local data = entity and g.invoke(entity, "IsValid", none) and g.get(entity, "data")
                        local entity_id = data and g.invoke(data, "get_entityId", none)
                        if entity_id then
                            local bucket = by_entity[entity_id]
                            if not bucket then
                                bucket = {}
                                by_entity[entity_id] = bucket
                            end
                            bucket[#bucket + 1] = {obj = obj, config = config_id, has_button = has_button, data = data}
                        end
                    end
                end
            end
            snapshot.manager, snapshot.by_entity, snapshot.loaded = manager, by_entity, true
        end
        local bucket = snapshot.by_entity and snapshot.by_entity[info.entity_id]
        if bucket then
            for i = 1, #bucket do
                local entry = bucket[i]
                if entry.config == target.interact_id then
                    local obj = entry.obj
                    local pos = g.invoke(obj, "GetWorldPosition", none)
                    local interact_data = g.invoke(obj, "get_Data", none)
                    info.object, info.manager = obj, snapshot.manager
                    info.attack = not entry.has_button
                    info.pos = pos
                    info.range = effective_interact_range(g, obj, interact_data)
                    info.forward = g.get(interact_data, "hostForward")
                    info.host_start, info.host_range = g.get(obj, "m_HostStartAngle"), g.get(obj, "m_HostAngleRange")
                    local tr = g.invoke(entry.data, "get_transform", none)
                    info.ignore_transform = tr and g.invoke(tr, "GetRawTransform", none)
                    return info
                end
            end
        end
        return info
    end
    local manager, array, count = world.interactions(scene)
    local star_fallback = nil
    for i = 0, (count or 0) - 1 do
        local obj = g.invoke(array, "GetValue", int, i)
        local config_id = g.invoke(obj, "GetConfigId", none)
        local correct_kind = (config_id == 30 and (event_pickup or target.kind == "egg"))
            or ((target.kind == "chest" or target.kind == "mimic" or target.kind == "wumi" or target.kind == "star") and config_id ~= 30)
            or (target.kind == "gather" and config_id == target.interact_id)
        local has_button = correct_kind and g.invoke(obj, "get_HasUIButton", none)
        local star_touch = target.kind == "star" and not has_button and (config_id == 10040 or config_id == 1008)
        if (has_button or star_touch or (correct_kind and target.kind == "gather" and hit_interactions[config_id]))
            and g.invoke(obj, "get_IsEnabled", none) then
            local host = g.invoke(obj, "get_Host", none)
            local entity = host and g.invoke(host, "GetWorldEntity", none)
            local data = entity and g.invoke(entity, "IsValid", none) and g.get(entity, "data")
            local entity_id = data and g.invoke(data, "get_entityId", none)
            if entity_id and (event_pickup or entity_id == info.entity_id) then
                local pos = g.invoke(obj, "GetWorldPosition", none)
                local matches = not event_pickup or (pos and targets.distance(g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z"),
                    target.x, target.y, target.z, 1))
                if matches then
                    local interact_data = g.invoke(obj, "get_Data", none)
                    local candidate = {
                        object = obj, manager = manager,
                        attack = target.kind == "gather" and not has_button,
                        touch_interact = star_touch or nil,
                        pos = pos, entity_id = entity_id,
                        range = effective_interact_range(g, obj, interact_data),
                        forward = g.get(interact_data, "hostForward"),
                        host_start = g.get(obj, "m_HostStartAngle"),
                        host_range = g.get(obj, "m_HostAngleRange"),
                    }
                    local tr = g.invoke(data, "get_transform", none)
                    candidate.ignore_transform = tr and g.invoke(tr, "GetRawTransform", none)
                    if not star_touch then
                        for k, v in pairs(candidate) do info[k] = v end
                        return info
                    elseif not star_fallback then
                        star_fallback = candidate
                    end
                end
            end
        end
    end
    if star_fallback then
        for k, v in pairs(star_fallback) do info[k] = v end
    end
    return info
end

local function is_breakable_unit(unit)
    return unit ~= nil and tostring(unit) == "Azur.Gameplay.Units.World.BreakableItem"
end

local function break_component(scene, unit)
    if not unit then return nil end
    local ok, component = pcall(scene.g.get, unit, "m_BreakComponent")
    return ok and component or nil
end

local function find_class(scene, key, ns, name)
    local cls = scene[key]
    if cls == nil then
        cls = scene.g.find(ns, name) or false
        scene[key] = cls
    end
    return cls or nil
end

-- AzurLuaHost passes &ref to il2cpp_field_set_value for instance reference fields,
-- while Unity IL2CPP expects the object pointer directly. Assign reference/struct
-- fields through managed FieldInfo.SetValue instead.
local function set_managed_field(scene, cls, obj, name, value)
    local g = scene.g
    scene.damage_fields = scene.damage_fields or {}
    local field = scene.damage_fields[name]
    if field == nil then
        local rtype = g.reflection_type(cls)
        field = rtype and g.invoke(rtype, "GetField", reflect_field_args, name) or false
        scene.damage_fields[name] = field
    end
    if not field then return false end
    g.invoke(field, "SetValue", reflect_set_args, obj, value)
    return true
end

local function in_daily_refresh(scene)
    local cls = find_class(scene, "break_component_class", "Lens.Gameplay.Modules.Azur", "BreakItemComponent")
    if not cls then return false end
    local ok, blocked = pcall(scene.g.invoke, cls, "IsInDailyRefreshBlockWindow", none)
    return ok and blocked == true
end

local function resolve_unready_status(scene, id, unit)
    if not world.gather_load_state then return "loading" end
    local state = world.gather_load_state(scene, id, unit)
    if state == "excluded" or state == "failed" then return "excluded" end
    if state == "ready" or state == "not_loading" then return "waiting" end
    return "loading"
end

local function unit_broken(g, unit)
    if g.invoke(unit, "GetStateComplete", none) == true then return true end
    if g.invoke(unit, "IsAlive", none) == false then return true end
    local ok, hp = pcall(g.invoke, unit, "GetHp", none)
    return ok and type(hp) == "number" and hp <= 0
end

local function is_break_component_broken(g, unit, bc)
    if not bc then return false end
    local ok_hb, has_broken = pcall(g.get, bc, "m_HasBroken")
    if ok_hb and has_broken == true then return true end
    local ok_ib, is_breaked = pcall(g.get, bc, "m_isBreaked")
    if ok_ib and is_breaked == true then return true end
    local ok_rd, request_drop = pcall(g.get, bc, "m_isRequestDrop")
    if ok_rd and request_drop == true then return true end
    local ok_tb, trigger_break = pcall(g.invoke, unit, "IsTriggerBreak", none)
    return ok_tb and trigger_break == true
end

local function unit_ready_for_damage(scene, id, unit)
    local g = scene.g
    if g.invoke(unit, "GetStateComplete", none) == true then return false, "waiting" end
    if is_break_component_broken(g, unit, break_component(scene, unit)) then return false, "waiting" end
    if g.invoke(unit, "IsAlive", none) ~= true then return false, resolve_unready_status(scene, id, unit) end
    local ok, hp = pcall(g.invoke, unit, "GetHp", none)
    if not ok or type(hp) ~= "number" or hp <= 0 then return false, resolve_unready_status(scene, id, unit) end
    return true
end

local function matching_element(g, bc, spawner_id)
    local ok, prop = pcall(g.get, bc, "m_PropertyData")
    if ok and prop then
        local adv_ok, adv = pcall(g.get, prop, "m_advElemental")
        if adv_ok and adv then
            local cnt_ok, count = pcall(g.invoke, adv, "get_Count", none)
            if cnt_ok and type(count) == "number" and count > 0 then
                local item_ok, elem = pcall(g.invoke, adv, "get_Item", int, 0)
                if item_ok and type(elem) == "number" and elem > 0 then return elem end
            end
        end
    end
    return targets.gather_element(spawner_id)
end

local function handle_valid(g, handle)
    if not handle then return false end
    local ok, valid = pcall(g.invoke, handle, "IsValid", none)
    return not ok or valid ~= false
end

-- Some wild plants and elemental breakables spawn at 0/N HP while still uncollected
-- (complete=false, m_HasBroken=false). Their F-key button stays CanTrigger=false and
-- IsAlive() is false, yet sending OnEntityTakenDamage (or tool SetDamageRecord) breaks
-- and completes them cleanly without entering combat.
local function zero_hp_unbroken_full_hp(scene, unit)
    if not is_breakable_unit(unit) then return nil end
    local bc = break_component(scene, unit)
    if not bc then return nil end
    local g = scene.g
    if g.invoke(unit, "GetStateComplete", none) == true then return nil end
    if g.invoke(unit, "IsAlive", none) ~= false then return nil end
    if is_break_component_broken(g, unit, bc) then return nil end
    local ok_hp, hp = pcall(g.invoke, unit, "GetHp", none)
    local ok_fhp, full_hp = pcall(g.invoke, unit, "GetFullHp", none)
    if not ok_hp or type(hp) ~= "number" or hp > 0
        or not ok_fhp or type(full_hp) ~= "number" or full_hp <= 0 then
        return nil
    end
    return full_hp
end

local function send_damage_record(scene, unit, target_pos, dmg, elem)
    local g = scene.g
    local data = player(scene)
    local attacker = data and g.invoke(data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local target_handle = g.invoke(unit, "GetBreakItemEntityHandle", none)
    if not handle_valid(g, target_handle) then return false, "loading" end
    if not attacker then return false, "waiting" end
    local dr_class = find_class(scene, "damage_record_class", "Lens.Gameplay.Modules.BigWorld", "DamageRecord")
    if not dr_class then return false, "waiting" end
    local dr = g.new(dr_class, none)
    if not (set_managed_field(scene, dr_class, dr, "attacker", attacker)
        and set_managed_field(scene, dr_class, dr, "TargetEntity", target_handle)
        and set_managed_field(scene, dr_class, dr, "position", target_pos)) then
        return false, "waiting"
    end
    g.set(dr, "damage", dmg)
    g.set(dr, "RealDamage", dmg)
    g.set(dr, "ExpectedHpChange", dmg)
    g.set(dr, "type", damage_melee_physical)
    g.set(dr, "damageElementalType", elem or 0)
    g.invoke(unit, "OnEntityTakenDamage", damage_record_args, dr)
    return true
end

local function direct_elemental_damage(scene, id, unit, bc, target, info)
    if in_daily_refresh(scene) then return "daily_refresh" end
    local g = scene.g
    local target_pos = info.pos or g.invoke(unit, "GetCurrentPos", none)
    if not target_pos then return resolve_unready_status(scene, id, unit) end
    local range = (info.range and info.range > 0) and info.range
        or targets.gather_range(target.interact_id, target.category, target.scale)
    if not placement.in_direct_range(scene, world.player(scene), target_pos, range + direct_range_tolerance) then
        return "waiting"
    end
    local ready, status = unit_ready_for_damage(scene, id, unit)
    if not ready then
        local full_hp = zero_hp_unbroken_full_hp(scene, unit)
        if full_hp then
            local elem = matching_element(g, bc, target.spawner_id)
            local ok, err_status = send_damage_record(scene, unit, target_pos, math.max(10, full_hp), elem)
            return ok and "sent_quick" or err_status
        end
        return status
    end
    local elem = matching_element(g, bc, target.spawner_id)
    local dealt = false
    for _ = 1, max_elemental_hits do
        if dealt and unit_broken(g, unit) then return "sent_quick" end
        local hp_before = g.invoke(unit, "GetHp", none)
        if not hp_before or hp_before <= 0 then return dealt and "sent_quick" or resolve_unready_status(scene, id, unit) end
        local dmg = math.max(10, type(hp_before) == "number" and hp_before or 10)
        local ok, err_status = send_damage_record(scene, unit, target_pos, dmg, elem)
        if not ok then return err_status end
        dealt = true
        if unit_broken(g, unit) then return "sent_quick" end
        local hp_after = g.invoke(unit, "GetHp", none)
        if not hp_after or not hp_before or hp_after >= hp_before then break end
    end
    return dealt and unit_broken(g, unit) and "sent_quick" or "waiting"
end

local function direct_zero_hp_break(scene, unit, target, info)
    local full_hp = zero_hp_unbroken_full_hp(scene, unit)
    if not full_hp then return nil end
    if scene.in_battle then return "battle_blocked" end
    if in_daily_refresh(scene) then return "daily_refresh" end
    local g = scene.g
    local target_pos = info.pos or g.invoke(unit, "GetCurrentPos", none)
    if not target_pos then return nil end
    local range = (info.range and info.range > 0) and info.range
        or targets.gather_range(target.interact_id, target.category, target.scale)
    if not placement.in_direct_range(scene, world.player(scene), target_pos, range + direct_range_tolerance) then
        return nil
    end
    local ok, status = send_damage_record(scene, unit, target_pos, math.max(10, full_hp), 0)
    return ok and "sent_quick" or status
end

local function configured_tool_type(scene, bc, target)
    local g = scene.g
    local ok_tt, tool_type = pcall(g.get, bc, "m_ToolTypeId")
    if ok_tt and type(tool_type) == "number" and tool_type > 0 then return tool_type end
    local ok_id, item_id = pcall(g.get, bc, "breakItemId")
    if ok_id and type(item_id) == "number" and item_id > 0 then
        local ok_ov, is_overwrite = pcall(g.get, bc, "isOverwrite")
        local overwrite = ok_ov and is_overwrite ~= 0
        local tbl = find_class(scene, overwrite and "breakable_overwrite_table" or "breakable_template_table",
            "Azur.Gameplay.Table",
            overwrite and "TDWorldBreakableOverwriteTable" or "TDWorldBreakableTemplateTable")
        if tbl then
            local ok_row, row = pcall(g.invoke, tbl, "GetData", int, item_id)
            if ok_row and row then
                local ok_val, tid = pcall(g.invoke, row, "get_toolTypeID", none)
                if ok_val and type(tid) == "number" and tid > 0 then return tid end
            end
        end
    end
    return target.category == "gather_trees" and 1 or 2
end

local function direct_tool_hit(scene, id, unit, bc, target, info)
    if in_daily_refresh(scene) then return "daily_refresh" end
    local g = scene.g
    local hit_point = info.pos or g.invoke(unit, "GetCurrentPos", none)
    if not hit_point then return resolve_unready_status(scene, id, unit) end
    local range = math.max(tool_direct_range,
        (info.range and info.range > 0) and info.range or targets.gather_range(target.interact_id, target.category, target.scale))
    if not placement.in_direct_range(scene, world.player(scene), hit_point, range + direct_range_tolerance) then
        return "waiting"
    end
    local ready, status = unit_ready_for_damage(scene, id, unit)
    local zero_hp_rescue = false
    if not ready then
        if zero_hp_unbroken_full_hp(scene, unit) then
            zero_hp_rescue = true
        else
            return status
        end
    end
    local tool_type = configured_tool_type(scene, bc, target)
    local store_cls = find_class(scene, "tool_store_class", "Lens.Gameplay.UI", "CollectionToolStore")
    local store = store_cls and g.invoke(store_cls, "GetStore", none)
    if not store or not g.invoke(store, "CanUseCollectionTool", none)
        or not g.invoke(store, "HasUsableTool", int, tool_type) then
        return "no_tool"
    end
    local tool_cfg = g.invoke(store, "GetBestToolConfigId", int, tool_type)
    if not tool_cfg or tool_cfg <= 0 then return "no_tool" end
    local tool_tbl = find_class(scene, "tool_table", "Azur.Gameplay.Table", "TDCollectionToolTable")
    local tool_row = tool_tbl and g.invoke(tool_tbl, "GetData", int, tool_cfg)
    local damage = tool_row and g.invoke(tool_row, "get_damage", none)
    if not damage or damage <= 0 then return "no_tool" end
    if zero_hp_rescue then
        g.invoke(unit, "SetDamageRecord", set_damage_args,
            hit_point, damage, tool_type, tool_cfg, interact_collect_tool)
        return "sent_quick"
    end
    local dealt = false
    for _ = 1, max_tool_hits do
        if dealt and unit_broken(g, unit) then return "sent_quick" end
        local hp_before = g.invoke(unit, "GetHp", none)
        if not hp_before or hp_before <= 0 then return dealt and "sent_quick" or resolve_unready_status(scene, id, unit) end
        g.invoke(unit, "SetDamageRecord", set_damage_args,
            hit_point, damage, tool_type, tool_cfg, interact_collect_tool)
        dealt = true
        if unit_broken(g, unit) then return "sent_quick" end
        local hp_after = g.invoke(unit, "GetHp", none)
        if not hp_after or hp_after >= hp_before then break end
    end
    return dealt and unit_broken(g, unit) and "sent_quick" or "waiting"
end

function M.gather_here(scene, id, target, pos, allow_attack, ready_only, snapshot)
    if target.kind == "gather" and (tool_buttons[target.interact_id] or target.interact_id == 8002) then
        local unit = id and world.map_unit(scene, id)
        local bc = break_component(scene, unit)
        if bc then
            if not unit_ready_for_damage(scene, id, unit) and not zero_hp_unbroken_full_hp(scene, unit) then
                return false
            end
            if target.interact_id == 8002 then
                if not allow_attack then return false end
                local target_handle = scene.g.invoke(unit, "GetBreakItemEntityHandle", none)
                if not handle_valid(scene.g, target_handle) then return false end
                local unit_pos = scene.g.invoke(unit, "GetCurrentPos", none)
                return placement.in_elemental_safe_range(scene, pos, unit_pos, targets.gather_range(8002))
            end
            local unit_pos = scene.g.invoke(unit, "GetCurrentPos", none)
            local range = math.max(tool_direct_range, targets.gather_range(target.interact_id, target.category, target.scale))
            return placement.in_direct_range(scene, pos, unit_pos, range)
        elseif is_breakable_unit(unit) then
            return false
        end
    end
    local info = target_context(scene, id, target, snapshot)
    if not info.object then return false end
    if info.attack then return allow_attack and placement.in_attack_range(scene, pos, info.pos) end
    if scene.g.invoke(info.object, "get_CanTrigger", none) then return true end
    -- Simple collection (63/84/85) ignores player facing, so an untriggerable button
    -- will not become triggerable by turning in place; require moving closer unless it
    -- is a 0/N HP uncollected plant that direct_zero_hp_break can collect in place.
    if simple_interactions[target.interact_id] then
        local range = (info.range and info.range > 0) and info.range
            or targets.gather_range(target.interact_id, target.category, target.scale)
        return info.unit ~= nil and zero_hp_unbroken_full_hp(scene, info.unit) ~= nil
            and placement.in_direct_range(scene, pos, info.pos, range + direct_range_tolerance)
    end
    -- The button may be out of view until the character turns in place.
    return not ready_only and placement.in_interact_range(scene, pos, info)
end

local function button_map_id(g, object)
    local host = object and g.invoke(object, "get_Host", none)
    local entity = host and g.invoke(host, "GetWorldEntity", none)
    local data = entity and g.invoke(entity, "IsValid", none) and g.get(entity, "data")
    if data then
        local ok, id = pcall(g.invoke, data, "get_worldMapId", none)
        if ok then return id end
    end
end

function M.visible_gather(scene, categories, selectable, include_ready, tracked)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_InteractMgr", none)
    local ui = manager and g.get(manager, "m_UIController")
    local buttons = ui and g.invoke(ui, "get_CurrentShowButtonDatas", none)
    local objects = manager and g.get(manager, "m_AllWorldInteracts")
    if not objects then return end
    local function candidate(object, config, sid)
        if not object or not g.invoke(object, "get_IsEnabled", none) or not g.invoke(object, "get_HasUIButton", none) then return end
        local id = button_map_id(g, object)
        if not id or id <= 0 then return end
        local scanned = scene.units and scene.units[id]
        local spawner_id = scanned and scanned.spawner_id
        local resource = targets.gather_resource(spawner_id)
        if not resource then
            local unit = world.map_unit(scene, id)
            spawner_id = unit and g.invoke(unit, "get_SpawnerId", none)
            resource = targets.gather_resource(spawner_id)
        end
        local category = resource and resource.category or (scanned and scanned.category)
        local selected = (tracked and tracked[spawner_id]) or (category and categories[category])
            or (not category and scanned and scanned.kind == "gather")
        local can_trigger = g.invoke(object, "get_CanTrigger", none) == true
        if not can_trigger and world.gather_excluded and world.gather_excluded(scene, id) then return end
        if not selected or not selectable(id, sid, spawner_id, function()
            return can_trigger
        end) then return end
        local pos = not world.gather_complete(scene, id)
            and not (world.gather_breaking and world.gather_breaking(scene, id))
            and g.invoke(object, "GetWorldPosition", none)
        if pos then
            return id, {kind = "gather", category = category, interact_id = config, spawner_id = spawner_id,
                x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")}, sid
        end
    end
    local function by_sid(sid)
        if g.invoke(objects, "ContainsKey", int, sid) then return g.invoke(objects, "get_Item", int, sid) end
    end
    for i = 0, (buttons and g.invoke(buttons, "get_Count", none) or 0) - 1 do
        local button = g.invoke(buttons, "get_Item", int, i)
        local config = g.invoke(button, "get_ConfigId", none)
        if simple_interactions[config] or tool_buttons[config] then
            local sid = g.invoke(button, "get_sId", none)
            local object = by_sid(sid)
            if object and g.invoke(object, "GetConfigId", none) == config then
                local id, target = candidate(object, config, sid)
                if id then return id, target, sid end
            end
        end
    end
    local function in_sid_set(set)
        local count = set and g.invoke(set, "get_Count", none) or 0
        if count == 0 then return end
        if count > (scene.collect_button_capacity or 0) then
            scene.collect_sid_type = scene.collect_sid_type or g.reflection_type(g.find("System", "Int32"))
            scene.collect_button_sids = g.invoke(scene.array, "CreateInstance", {"System.Type", "System.Int32"},
                scene.collect_sid_type, count)
            scene.collect_button_capacity = count
        end
        local sids = scene.collect_button_sids
        g.invoke(set, "CopyTo", {"System.Int32[]", "System.Int32"}, sids, 0)
        for i = 0, count - 1 do
            local sid = g.invoke(sids, "GetValue", int, i)
            local object = by_sid(sid)
            local config = object and g.invoke(object, "GetConfigId", none)
            if simple_interactions[config] or tool_buttons[config] then
                local id, target = candidate(object, config, sid)
                if id then return id, target, sid end
            end
        end
    end
    -- The live SID set and pending SIDs can be available before the UI data list catches up.
    if ui then
        local id, target, sid = in_sid_set(g.invoke(ui, "get_CurrentShowButtonSIDs", none))
        if id then return id, target, sid end
        id, target, sid = in_sid_set(g.get(ui, "m_PendingShowButtonSIDs"))
        if id then return id, target, sid end
    end
    if include_ready then
        local _, array, total = world.interactions(scene)
        for i = 0, (total or 0) - 1 do
            local object = g.invoke(array, "GetValue", int, i)
            local config = g.invoke(object, "GetConfigId", none)
            if (simple_interactions[config] or tool_buttons[config]) and g.invoke(object, "get_CanTrigger", none) then
                local sid = g.invoke(object, "GetSID", none)
                local id, target = candidate(object, config, sid)
                if id then return id, target, sid end
            end
        end
    end
end

local function landing_context(scene, id, target, search)
    if search and (search.thread or search.plan) then return search.info end
    local info = target_context(scene, id, target)
    if search then
        if search.cluster_points then info.cluster_points = search.cluster_points end
        if search.avoid_hostiles then info.avoid_hostiles = search.avoid_hostiles end
        search.info = info
    end
    return info
end

local transfer_callback_lua = [[
local done = CS.System.Array.CreateInstance(typeof(CS.System.Boolean), 1)
return CS.System.Action(function() done:SetValue(true, 0) end), done,
       CS.System.Action(function() done:SetValue(false, 0) end)
]]

function M.make_transfer_callback(scene, chunk_name)
    return function()
        local g = scene.g
        local slot = scene.collect_transfer_slot
        -- Reuse the cached XLua Action + bool[1] when the previous transfer completed normally
        -- so long sessions do not accumulate XLua DelegateBridge / luaRef entries.
        if slot and slot.done and slot.callback and slot.reset then
            local ok_get, finished = pcall(g.invoke, slot.done, "GetValue", int, 0)
            if ok_get and finished == true then
                local ok_reset = pcall(g.invoke, slot.reset, "Invoke", none)
                local ok_chk, after = pcall(g.invoke, slot.done, "GetValue", int, 0)
                if ok_reset and ok_chk and after == false then
                    return slot.callback, slot.check
                end
            end
        end
        local callback, values = run_game_lua(scene, transfer_callback_lua,
            chunk_name or "@Collectibles/transfer-completion")
        local done = g.invoke(values, "GetValue", int, 1)
        local ok_rst, reset = pcall(g.invoke, values, "GetValue", int, 2)
        local check = function() return g.invoke(done, "GetValue", int, 0) == true end
        if callback and done and ok_rst and reset then
            scene.collect_transfer_slot = {
                callback = callback,
                done = done,
                reset = reset,
                check = check
            }
        end
        return callback, check
    end
end

function M.teleport(scene, target, id, search)
    local info = target.kind == "egg_nest" and {} or landing_context(scene, id, target, search)
    if target.kind == "gather" and search and not search.transfer_callback then
        search.transfer_callback = M.make_transfer_callback(scene, "@Collectibles/transfer-completion")
    end
    return placement.teleport(scene, target, info, search)
end

function M.move(scene, target, id, search)
    local info = target.kind == "egg_nest" and {} or landing_context(scene, id, target, search)
    return placement.move(scene, target, info, search)
end

function M.recover_ground(scene, origin, search)
    if world.map_id(scene) ~= scene.map_id then return nil, "map_changed" end
    search = type(search) == "table" and search or {}
    if not search.transfer_callback then
        search.transfer_callback = M.make_transfer_callback(scene, "@Collectibles/air-recover-transfer")
    end
    return placement.recover_ground(scene, origin, search)
end

function M.escape_battle(scene, origin, away_from, search)
    if world.map_id(scene) ~= scene.map_id then return nil, "map_changed" end
    search = type(search) == "table" and search or {}
    if search.use_teleport and not search.transfer_callback then
        search.transfer_callback = M.make_transfer_callback(scene, "@Collectibles/battle-escape-transfer")
    end
    return placement.escape_battle(scene, origin, away_from, search)
end

function M.approach_nest(scene, nest, recovery, search)
    -- Recheck the live slot just before committing the sampled landing.
    local target = recovery
    if search.plan then
        target = world.nest_recovery_target(scene, nest, recovery.previous)
        if not target or target.missing.group_id ~= recovery.missing.group_id
            or target.missing.slot ~= recovery.missing.slot then return nil, "conditions_changed" end
    end
    local plan, reason = placement.approach_nest(scene, target, search)
    if reason == "unsafe_landing" and recovery.previous then return nil, "second_unsafe" end
    return plan, reason
end

function M.return_to_nest(scene, nest, search)
    return placement.move(scene, nest, {require_ground = true, range = 3, standoff = 1.1,
        standoff_rings = {2.3, 0.45}}, search)
end

function M.preload_terrain(scene, target)
    return placement.preload_terrain(scene, target)
end

function M.has_terrain_column(scene, target)
    local ok, loaded = pcall(placement.has_terrain_column, scene, target)
    if ok then return loaded end
    return nil
end

function M.adjust(scene, target, id, attempt, search)
    return placement.adjust(scene, target, landing_context(scene, id, target, search), attempt, search)
end

function M.face(scene, id, target)
    local info = target_context(scene, id, target)
    if target.kind == "egg_nest" and not info.object then return false end
    return placement.face(scene, target, info)
end

local function attack_resource(scene, info)
    local g = scene.g
    if not placement.in_attack_range(scene, world.player(scene), info.pos) then return end
    local input = scene.collect_input or g.find("Lens.Framework.Managers", "InputManager")
    if not input then return end
    scene.collect_input = input
    if g.invoke(input, "IsInputSystemForbid", none) or g.invoke(input, "IsForceDisable", none)
        or not g.invoke(input, "CheckCurrentInputMapHasAction", {"System.String"}, "MainAttack")
        or g.invoke(input, "GetKeyCache", {attack_key_args[1]}, attack_key) then return end
    g.invoke(input, "OnUITriggerKey", attack_key_args, attack_key, true)
    return function() g.invoke(input, "OnUITriggerKey", attack_key_args, attack_key, false) end
end

function M.interact(scene, id, target, allow_attack, ready_only, shown_sid, before_click)
    if world.map_id(scene) ~= scene.map_id then return "map_changed" end
    local gather = target.kind == "gather"
    local quick = gather and simple_interactions[target.interact_id]
    local tool = gather and tool_buttons[target.interact_id]
    local attack = gather and target.interact_id == 8002
    local g = scene.g
    if gather and shown_sid and not tool and not attack then
        local manager = g.invoke(scene.world, "get_InteractMgr", none)
        local objects = manager and g.get(manager, "m_AllWorldInteracts")
        local obj = objects and g.invoke(objects, "ContainsKey", int, shown_sid)
            and g.invoke(objects, "get_Item", int, shown_sid)
        if obj and g.invoke(obj, "GetConfigId", none) == target.interact_id and button_map_id(g, obj) == id
            and g.invoke(obj, "get_HasUIButton", none) then
            if g.invoke(obj, "get_IsEnabled", none) and g.invoke(obj, "get_CanTrigger", none) then
                -- A live, triggerable button in front of the player is genuinely collectible
                -- even if an earlier landing probe marked its ID unreachable.
                if g.invoke(manager, "TryTriggerButtonClick", int, shown_sid) then
                    if id and world.clear_unreachable_gather then world.clear_unreachable_gather(scene, id) end
                    return quick and "sent_quick" or "sent"
                end
                return "waiting", nil, true
            end
            if id and world.gather_excluded(scene, id) then return "excluded" end
            if quick and id then
                local unit = world.map_unit(scene, id)
                local rescued = unit and direct_zero_hp_break(scene, unit, target, {
                    pos = g.invoke(obj, "GetWorldPosition", none),
                    range = effective_interact_range(g, obj, g.invoke(obj, "get_Data", none))
                })
                if rescued then return rescued end
            end
            return "waiting", nil, false
        end
        if id and world.gather_excluded(scene, id) then return "excluded" end
        return "waiting", nil, false
    end
    if gather and id and world.gather_excluded(scene, id) then return "excluded" end
    if tool or attack then
        local unit = id and world.map_unit(scene, id)
        local bc = break_component(scene, unit)
        if bc then
            if attack and not allow_attack then return "skipped" end
            if scene.in_battle then return "battle_blocked" end
            local info = {unit = unit, pos = g.invoke(unit, "GetCurrentPos", none),
                          range = targets.gather_range(target.interact_id, target.category, target.scale)}
            if attack then return direct_elemental_damage(scene, id, unit, bc, target, info) end
            return direct_tool_hit(scene, id, unit, bc, target, info)
        elseif (id and not unit) or is_breakable_unit(unit) then
            if attack and not allow_attack then return "skipped" end
            return resolve_unready_status(scene, id, unit)
        end
    end
    if gather and shown_sid then
        local manager = g.invoke(scene.world, "get_InteractMgr", none)
        local objects = manager and g.get(manager, "m_AllWorldInteracts")
        local obj = objects and g.invoke(objects, "ContainsKey", int, shown_sid)
            and g.invoke(objects, "get_Item", int, shown_sid)
        if obj and g.invoke(obj, "GetConfigId", none) == target.interact_id and button_map_id(g, obj) == id
            and g.invoke(obj, "get_HasUIButton", none) then
            if not g.invoke(obj, "get_IsEnabled", none) or not g.invoke(obj, "get_CanTrigger", none) then
                return "waiting", nil, false
            end
            if g.invoke(manager, "TryTriggerButtonClick", int, shown_sid) then return quick and "sent_quick" or "sent" end
            return "waiting", nil, true
        end
        return "waiting", nil, false
    end
    -- A ready simple collection button can fire while GetIsIdle is still false.
    if ready_only and not quick then return "busy" end
    local info = target_context(scene, id, target)
    if not info.entity_id or info.entity_id <= 0 then
        return gather and resolve_unready_status(scene, id, info.unit) or "loading"
    end
    if target.kind == "egg" or target.kind == "egg_nest" then
        local status = run_game_lua(scene, egg_preflight:format(scene.map_id), "@Collectibles/egg-preflight")
        if status ~= "ready" then return status end
    end
    local obj = info.object
    if not obj then
        if gather and quick and info.unit then
            local rescued = direct_zero_hp_break(scene, info.unit, target, info)
            if rescued then return rescued end
        end
        return gather and resolve_unready_status(scene, id, info.unit) or "loading"
    end
    if info.attack and not allow_attack then return "skipped" end
    if info.attack and scene.in_battle then return "battle_blocked" end
    if not g.invoke(obj, "get_IsEnabled", none) then
        if gather and quick and info.unit then
            local rescued = direct_zero_hp_break(scene, info.unit, target, info)
            if rescued then return rescued end
        end
        return "waiting"
    end
    if info.attack then
        if placement.face(scene, target, info) then return "facing" end
        -- Clicking a hit-only resource can run the tool check and show its failure prompt.
        local release = attack_resource(scene, info)
        if release then return "attacked", release end
    elseif g.invoke(obj, "get_CanTrigger", none) then
        local sid = g.invoke(obj, "GetSID", none)
        if before_click then before_click() end
        if g.invoke(info.manager, "TryTriggerButtonClick", int, sid) then
            return quick and "sent_quick" or "sent"
        end
    elseif gather and quick and info.unit then
        local rescued = direct_zero_hp_break(scene, info.unit, target, info)
        if rescued then return rescued end
    elseif gather and not quick and placement.face(scene, target, info) then
        return "facing"
    end
    return "waiting"
end

return M
