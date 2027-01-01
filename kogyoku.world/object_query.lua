local world = require("world")
local M = {}
local none, int = {}, {"System.Int32"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}
local batch_limit = 64
local global_cooldown, map_cooldown = 30, 60
local unknown_state = 0
local kind_priority = {egg = 1, star = 2}
local next_global, next_map = 0, {}

-- The game Lua environment outlives a mod reload. Reserve the cooldown there
-- before calling the client, even when the client declines or throws.
-- Keep the original star-query key so hot-reloading shares the existing cooldown.
local submit = [[
local map_id, candidates = %d, {%s}
local key = "__AzurLua_WorldCollectibles_StarQuery"
local state = rawget(_G, key)
if not state then
    state = {next_global = 0, next_map = {}}
    rawset(_G, key, state)
end
local time = CS.UnityEngine.Time
local wait = math.max(state.next_global, state.next_map[map_id] or 0) - time.realtimeSinceStartupAsDouble
if wait > 0 then return 0, wait end

local service = AzurWorld.service.map
local ids = CS.System.Array.CreateInstance(typeof(CS.System.Int32), #candidates)
for i, id in ipairs(candidates) do ids[i - 1] = id end
local now = time.realtimeSinceStartupAsDouble
state.next_global, state.next_map[map_id] = now + %d, now + %d
local ok, accepted = pcall(function() return service:TryQueryObjectsComplete(ids, nil) end)
return #candidates, %d, ok and accepted == true
]]

local function prioritize(a, b)
    local a_priority, b_priority = kind_priority[a.kind] or 3, kind_priority[b.kind] or 3
    if a_priority ~= b_priority then return a_priority < b_priority end
    return a.id < b.id
end

function M.update(ctx, scene, scan, clock, enabled)
    if not next(scan.unknown)
        or clock < math.max(scene.next_query_check or 0, next_global, next_map[scene.map_id] or 0) then return end
    scene.next_query_check = clock + 5
    if world.map_id(scene) ~= scene.map_id then return end

    local g = scene.g
    local server = g.get(scan.service, "m_Server")
    if not server or g.get(scan.service, "m_ScenePrepared") ~= true then return end
    local pending = g.get(server, "m_QueryStateDic")
    local attempted = scene.query_attempted or {}
    local candidates = {}
    for id, kind in pairs(scan.unknown) do
        if enabled[kind] and not attempted[id] then
            candidates[#candidates + 1] = {id = id, kind = kind}
        end
    end
    table.sort(candidates, prioritize)
    local ids = {}
    for _, candidate in ipairs(candidates) do
        local id = candidate.id
        if g.invoke(scan.service, "GetObjectCompleteState", int, id) == unknown_state
            and (not pending or not g.invoke(pending, "ContainsKey", int, id))
            and (candidate.kind == "star" or g.invoke(server, "ShouldQueryObjectInfo", int, id)) then
            ids[#ids + 1] = id
            if #ids == batch_limit then break end
        end
    end
    if #ids == 0 then return end
    if not scene.query_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        local player = g.invoke(manager, "get_PlayerManager", none)
        scene.query_env = assert(g.get(player, "luaEnv"))
    end
    local source = submit:format(scene.map_id, table.concat(ids, ","),
                                 global_cooldown, map_cooldown, map_cooldown)
    local values = g.invoke(scene.query_env, "DoString", script_args, source, "@Collectibles/object-sync", nil)
    local count = g.invoke(values, "GetValue", int, 0)
    local wait = g.invoke(values, "GetValue", int, 1)
    scene.next_query_check = clock + math.max(5, wait)
    if count > 0 then
        next_global, next_map[scene.map_id] = clock + global_cooldown, clock + map_cooldown
        scene.query_attempted = attempted
        for _, id in ipairs(ids) do attempted[id] = true end
        local accepted = g.invoke(values, "GetValue", int, 2)
        ctx.log(("点位状态同步 · 地图 %d · %d 个点位 · %s"):format(scene.map_id, count,
            accepted and "已提交" or "客户端未接受"))
    end
end

-- 采集只读预筛：按离玩家由近到远，以温和频率（2s/批、64点/批）向客户端只读查询
-- GetObjectCompleteState == 0（未知状态）的待采点，提前剔除服务端已采/冷却中的空点。
local gather_query_interval = 2.0
local gather_next_global = 0
local submit_gather = [[
local map_id, candidates = %d, {%s}
local key = "__AzurLua_WorldCollectibles_GatherQuery"
local state = rawget(_G, key)
if not state then
    state = {next_at = 0}
    rawset(_G, key, state)
end
local time = CS.UnityEngine.Time
local wait = state.next_at - time.realtimeSinceStartupAsDouble
if wait > 0 then return 0, wait, false end

local service = AzurWorld.service.map
local ids = CS.System.Array.CreateInstance(typeof(CS.System.Int32), #candidates)
for i, id in ipairs(candidates) do ids[i - 1] = id end
state.next_at = time.realtimeSinceStartupAsDouble + %.2f
local ok, accepted = pcall(function() return service:TryQueryObjectsComplete(ids, nil) end)
return #candidates, %.2f, ok and accepted == true
]]

function M.query_gather_unknowns(ctx, scene, attempted_collect, clock)
    if not scene or not scene.units or not scene.map_id then return end
    if world.frame_expired and world.frame_expired(scene) then return end
    if clock < math.max(scene.next_gather_query or 0, gather_next_global) then return end
    if world.map_id(scene) ~= scene.map_id then return end
    local g = scene.g
    local ok_s, svc_root = pcall(g.invoke, scene.world, "get_service", none)
    local service = ok_s and svc_root and g.get(svc_root, "map")
    if not service then return end
    local server = g.get(service, "m_Server")
    if not server or g.get(service, "m_ScenePrepared") ~= true then return end
    local pending = g.get(server, "m_QueryStateDic")
    local queried = scene.gather_query_attempted or {}
    local ppos = world.player(scene)
    local px, py, pz
    if ppos then
        px, py, pz = g.get(ppos, "x"), g.get(ppos, "y"), g.get(ppos, "z")
    end
    local candidates = {}
    for id, target in pairs(scene.units) do
        if target.kind == "gather" and not queried[id]
            and not (attempted_collect and attempted_collect[id]) then
            local ok_st, st = pcall(g.invoke, service, "GetObjectCompleteState", int, id)
            if ok_st and st == unknown_state then
                local in_flight = pending and g.invoke(pending, "ContainsKey", int, id) == true
                if not in_flight then
                    local d2 = (px and target.x) and ((target.x - px)^2 + (target.y - py)^2 + (target.z - pz)^2) or id
                    candidates[#candidates + 1] = {id = id, d2 = d2}
                end
            else
                queried[id] = true
            end
        end
    end
    scene.gather_query_attempted = queried
    if #candidates == 0 then
        scene.next_gather_query = clock + 5
        return
    end
    table.sort(candidates, function(a, b)
        if a.d2 ~= b.d2 then return a.d2 < b.d2 end
        return a.id < b.id
    end)
    local ids = {}
    for i = 1, math.min(#candidates, batch_limit) do
        ids[#ids + 1] = candidates[i].id
    end
    if not scene.query_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        local player = manager and g.invoke(manager, "get_PlayerManager", none)
        scene.query_env = player and g.get(player, "luaEnv")
    end
    if not scene.query_env then
        scene.next_gather_query = clock + 5
        return
    end
    local source = submit_gather:format(scene.map_id, table.concat(ids, ","),
        gather_query_interval, gather_query_interval)
    local ok_do, values = pcall(g.invoke, scene.query_env, "DoString", script_args, source, "@Collectibles/gather-sync", nil)
    if not ok_do or not values then
        scene.next_gather_query = clock + 5
        return
    end
    local count = g.invoke(values, "GetValue", int, 0) or 0
    local wait = g.invoke(values, "GetValue", int, 1) or gather_query_interval
    scene.next_gather_query = clock + math.max(gather_query_interval, wait)
    if count > 0 then
        gather_next_global = clock + gather_query_interval
        for _, id in ipairs(ids) do queried[id] = true end
    end
end

return M
