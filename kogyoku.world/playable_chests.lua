local targets = require("targets")
local M = {}
local none, int, object_arg = {}, {"System.Int32"}, {"System.Object"}
local playable_namespace = "Lens.Gameplay.Modules.Azur"
local playable_array = {playable_namespace .. ".PlayableUnit[]", "System.Int32"}
local world_id_count = 0x100000000
local object_collected = 2
-- CN playable.objectAoiRanges (type 2) and the runtime-generated rewards
-- of challenge 10145 (type 14). Each trio is gold, iron, then wood.
local first_challenge_reward = {
    [10039] = 25, [10041] = 27, [10048] = 16, [10053] = 26, [10077] = 19,
    [10107] = 34, [10117] = 35, [10145] = 8, [12061] = 13, [12081] = 21, [20017] = 31,
    [20018] = 20, [20039] = 17, [20040] = 30, [20041] = 28, [20042] = 26,
    [20116] = 26, [20117] = 28, [20118] = 26, [20134] = 30
}
local reward_spawners = {[0] = 50030, [1] = 50010, [2] = 50000}

function M.begin(scene, service)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_PlayableUnitMgr", none)
    if not manager then return end
    local units = g.invoke(manager, "get_PlayableUnits", none)
    local count = g.invoke(units, "get_Count", none)
    if count == 0 then return end
    local unit_type = g.reflection_type(g.find(playable_namespace, "PlayableUnit"))
    local spawner = g.find("Azur.Gameplay.WorldPlayable", "PlayableObjectSpawner")
    local copy = g.invoke(scene.array, "CreateInstance", {"System.Type", "System.Int32"}, unit_type, count)
    g.invoke(g.invoke(units, "get_Values", none), "CopyTo", playable_array, copy, 0)
    return {array = copy, count = count, index = 0, spawner_type = spawner and g.reflection_type(spawner),
            service = service}
end

local function remember(g, matches, parent_id, object_id, chest_type, pos, unit, obj, legacy)
    if not pos then return end
    -- Playable children can share world-map ID 0. Their parent and child IDs
    -- identify them independently of the ordinary signed 32-bit map IDs.
    local id = parent_id * world_id_count + object_id
    matches[id] = {kind = "chest", chest_type = chest_type, pos = pos, unit = unit,
                   playable_object = obj, legacy_playable = legacy,
                   x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")}
end

local function is_initial_object(g, late, id)
    return not late or not g.invoke(late, "Contains", int, id)
end

local function is_challenge_reward(g, playable, parent_id, obj, id, spawner_id)
    local first = first_challenge_reward[parent_id]
    if first and reward_spawners[id - first] == spawner_id then return true end

    local config
    -- Type 17 preplaces its holy reward at child 0 without a chest tag.
    if id == 0 and spawner_id == 50040 then
        config = g.invoke(playable, "get_Config", none)
        if config and g.invoke(config, "get_type", none) == 17 then return true end
    end

    local object_config = g.get(obj, "m_Cfg")
    if not object_config or g.get(object_config, "addPlayableAoiItem") or
        not g.get(object_config, "forceReset") then return false end
    local tag = g.invoke(obj, "get_tag", none)
    if not tag or (tag ~= "chest" and not tag:match("^chest_%d+$")) then return false end

    config = config or g.invoke(playable, "get_Config", none)
    local rewards = config and g.invoke(config, "get_statusReward", none)
    if not rewards or g.invoke(rewards, "get_Count", none) == 0 then return false end
    -- Independently placed chests are registered by child ID and spawner in the AOI table.
    local placements = "|" .. (g.invoke(config, "get_objectAoiRanges", none) or "")
    return not placements:find(("|%d#%d#"):format(id, spawner_id), 1, true)
end

local function legacy_chests(g, playable, parent_id, late, matches)
    local objects = g.get(playable, "m_PlayableObjects")
    for i = 0, g.invoke(objects, "get_Count", none) - 1 do
        local obj = g.invoke(objects, "get_Item", int, i)
        local spawner_id = g.invoke(obj, "get_SpawnerID", none)
        local kind, chest_type = targets.kind(spawner_id)
        if kind == "chest" then
            local id = g.invoke(obj, "get_id", none)
            if not is_challenge_reward(g, playable, parent_id, obj, id, spawner_id) and is_initial_object(g, late, id)
                and g.invoke(obj, "get_Complete", none) == false and g.invoke(obj, "IsInstanceCreated", none)
                and not g.invoke(obj, "get_PreloadHide", none) then
                local entity = g.invoke(obj, "get_entity", none)
                if entity and g.invoke(entity, "IsValid", none) and not g.invoke(entity, "get_IsObjInactive", none) then
                    local transform = g.invoke(entity, "get_transform", none)
                    local model = transform and g.invoke(transform, "get_gameObject", none)
                    if model and g.invoke(model, "get_activeInHierarchy", none) then
                        remember(g, matches, parent_id, id, chest_type, g.invoke(obj, "GetWorldPosition", none),
                                 nil, obj, true)
                    end
                end
            end
        end
    end
end

local function collect_spawned_chest(g, playable, parent_id, obj, late, matches, service)
    local template = g.invoke(obj, "get_spawnerTpl", none)
    if not template then return end
    local spawner_id = g.invoke(template, "get_id", none)
    local kind, chest_type = targets.kind(spawner_id)
    if kind ~= "chest" then return end

    local id = g.invoke(obj, "get_id", none)
    local unit = g.invoke(obj, "get_sealedUnit", none)
    local map_id = unit and g.invoke(unit, "get_WorldMapId", none)
    local match = matches[map_id]
    local complete = g.invoke(obj, "get_StateComplete", none)
    if complete == true or is_challenge_reward(g, playable, parent_id, obj, id, spawner_id)
        or (map_id and map_id ~= 0 and g.invoke(service, "GetObjectCompleteState", int, map_id) == object_collected) then
        -- The chest can already be present through the legacy objects or the world registry.
        matches[parent_id * world_id_count + id] = nil
        if match and match.kind == "chest" then matches[map_id] = nil end
    elseif unit and complete == false and not match and is_initial_object(g, late, id) and not g.invoke(unit, "IsDispose", none)
        and g.invoke(unit, "get_LogicActive", none) and g.invoke(unit, "get_ViewActive", none)
        -- A playable can retain an active world unit after its scene instance disappears.
        and g.invoke(unit, "get_WorldInstance", none) then
        remember(g, matches, parent_id, id, chest_type, g.invoke(unit, "GetCurrentPos", none), unit, obj)
    end
end

local function spawned_chests(g, playable, parent_id, late, matches, scan)
    local objects = g.get(playable, "m_NewPlayableObjects")
    for i = 0, g.invoke(objects, "get_Count", none) - 1 do
        local obj = g.invoke(objects, "get_Item", int, i)
        if g.invoke(scan.spawner_type, "IsInstanceOfType", object_arg, obj) then
            collect_spawned_chest(g, playable, parent_id, obj, late, matches, scan.service)
        end
    end
end

function M.step(g, scan, matches)
    local limit = math.min(scan.index + 8, scan.count)
    for i = scan.index, limit - 1 do
        local playable = g.invoke(scan.array, "GetValue", int, i)
        local parent_id = g.invoke(playable, "get_id", none)
        if parent_id > 0 and g.invoke(playable, "get_initialized", none) then
            local late = g.get(playable, "m_ItemObjIdAddedAfterInit")
            legacy_chests(g, playable, parent_id, late, matches)
            if scan.spawner_type then spawned_chests(g, playable, parent_id, late, matches, scan) end
        end
    end
    scan.index = limit
    return limit < scan.count
end

return M
