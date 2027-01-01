local world = require("world")
local placement = require("collect_placement")
local stars = require("stars")
local exploration_points = require("exploration_points")
local M = {}

local VK_LBUTTON, VK_SHIFT, VK_CONTROL, VK_MENU = 0x01, 0x10, 0x11, 0x12
local none, int_arg, str_arg, type_arg = {}, {"System.Int32"}, {"System.String"}, {"System.Type"}
local single3 = {"System.Single", "System.Single", "System.Single"}
local vector3_arg, object_arg = {"UnityEngine.Vector3"}, {"UnityEngine.Object"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}
local ray_args = {"UnityEngine.Vector3", "UnityEngine.Vector3", "System.Single", "System.Int32",
                  "UnityEngine.QueryTriggerInteraction"}
local transfer_args = {"UnityEngine.Vector3", "UnityEngine.Vector3", "System.Action"}
local pose_args = {"UnityEngine.Vector3", "UnityEngine.Quaternion"}

local probe_timeout, probe_grace = 1.5, 0.15
local transfer_timeout, settle_timeout = 15, 2
local message_duration = 3
local surface_lift, water_lift, fallback_lift = 0.35, 0.5, 20
local invert_step = 100
local degrees = 180 / math.pi

function M.new()
    return {left_down = false, in_map = false, clock = 0}
end

local function set_message(state, text, ttl)
    state.message = text
    state.message_until = text and ttl and (state.clock + ttl) or nil
end

local function release_probe(state, ctx)
    local active = state.active
    if not active or not active.probe_release then return end
    local release = active.probe_release
    active.probe_release, active.probe_ready = nil, nil
    local ok, err = pcall(release)
    if not ok and ctx and ctx.log then
        ctx.log("大地图传送 · 清理地形探针 · " .. tostring(err))
    end
end

local LOCK_OWNER = "kogyoku.world"
local run_game_lua

local function release_lock(state, ctx, g)
    if not state or not state.lock_held then return end
    state.lock_held = false
    local gg = g or (ctx and ctx.game)
    if not gg then return end
    local source = string.format([[
        local lk = package.loaded["__kogyoku_runner_lock"]
        local owner = %q
        if type(lk) == "table" and lk.owner == owner then
            lk.owner = nil
            lk.stop_fn = nil
            lk.cancel_owner = nil
        end
        return "ok"
    ]], LOCK_OWNER)
    pcall(run_game_lua, state, gg, source, "@Collectibles/map-lock-release")
end

function M.reset(state, ctx)
    if not state then return end
    release_probe(state, ctx)
    release_lock(state, ctx, nil)
    state.active = nil
    state.in_map = false
    state.left_down = false
    state.env = nil
    state.message, state.message_until = nil, nil
end

local function vector(state, g, x, y, z)
    state.v3 = state.v3 or g.find("UnityEngine", "Vector3")
    return g.new(state.v3, single3, x, y, z)
end

run_game_lua = function(state, g, source, name)
    if not state.env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        local player_mgr = manager and g.invoke(manager, "get_PlayerManager", none)
        state.env = player_mgr and g.get(player_mgr, "luaEnv")
    end
    if not state.env then return nil end
    local values = g.invoke(state.env, "DoString", script_args, source, name, nil)
    return g.invoke(values, "GetValue", int_arg, 0), values
end

local function lock_owner(state, g)
    local ok, value = pcall(run_game_lua, state, g, [[
        local lk = package.loaded["__kogyoku_runner_lock"]
        return lk and tostring(lk.owner or "") or ""
    ]], "@Collectibles/map-lock-owner")
    if ok and type(value) == "string" then return value end
    return ""
end

local function acquire_lock(state, g)
    local source = string.format([[
        local lk = package.loaded["__kogyoku_runner_lock"]
        if type(lk) ~= "table" then
            lk = { owner = nil, stop_fn = nil }
            package.loaded["__kogyoku_runner_lock"] = lk
        end
        local owner = %q
        if lk.owner and lk.owner ~= owner then return "busy:" .. tostring(lk.owner) end
        lk.owner = owner
        lk.cancel_owner = nil
        lk.stop_fn = function() lk.cancel_owner = owner end
        return "ok"
    ]], LOCK_OWNER)
    local ok, value = pcall(run_game_lua, state, g, source, "@Collectibles/map-lock-acquire")
    if ok and value == "ok" then return true, "" end
    if ok and type(value) == "string" then return false, value end
    return false, "err:lock"
end

local function is_unity_alive(state, g, obj)
    if not obj then return false end
    state.unity_object = state.unity_object or g.find("UnityEngine", "Object")
    if not state.unity_object then return true end
    return g.invoke(state.unity_object, "op_Implicit", object_arg, obj) == true
end

local function is_focused(state, g)
    local ok, focused = pcall(function()
        state.application = state.application or g.find("UnityEngine", "Application")
        if not state.application then return true end
        return g.invoke(state.application, "get_isFocused", none) == true
    end)
    return ok and focused == true
end

local function is_typing(state, g)
    local ok, typing = pcall(function()
        state.event_system = state.event_system or g.find("UnityEngine.EventSystems", "EventSystem")
        if not state.event_system then return false end
        local current = g.invoke(state.event_system, "get_current", none)
        if not is_unity_alive(state, g, current) then return false end
        local selected = g.invoke(current, "get_currentSelectedGameObject", none)
        if not is_unity_alive(state, g, selected) then return false end
        if state.input_types == nil then
            state.input_types = {}
            for _, spec in ipairs({{"TMPro", "TMP_InputField"}, {"UnityEngine.UI", "InputField"}}) do
                local t = g.find(spec[1], spec[2])
                if t then state.input_types[#state.input_types + 1] = g.reflection_type(t) end
            end
        end
        for _, typ in ipairs(state.input_types) do
            local field = g.invoke(selected, "GetComponent", type_arg, typ)
            if is_unity_alive(state, g, field) and g.invoke(field, "get_isFocused", none) == true then
                return true
            end
        end
        return false
    end)
    return ok and typing == true
end

local function is_tip_open(scene)
    local g = scene.g
    scene.ui = scene.ui or g.find("Azur.Gameplay.UI", "UIManager")
    return scene.ui and g.invoke(scene.ui, "IsPageOpeningOrOpened", str_arg, "pageCommonTip") == true
end

local function player_data(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_playerMgr", none)
    return manager and g.invoke(manager, "get_myPlayerData", none)
end

local function is_reviving(scene)
    local data = player_data(scene)
    return data and scene.g.invoke(data, "GetIsReviveStatus", none) == true
end

local function control_transform(scene)
    local g = scene.g
    local data = player_data(scene)
    local control = data and g.invoke(data, "GetPlayerMainControl", {"System.Boolean"}, false)
    local entity = control and g.invoke(control, "get_entity", none)
    local edata = entity and g.get(entity, "data")
    return edata and g.invoke(edata, "get_transform", none)
end

local function current_yaw(scene)
    local ok, yaw = pcall(function()
        local tr = control_transform(scene)
        if not tr then return 0 end
        local forward = scene.g.invoke(tr, "get_forward", none)
        if not forward then return 0 end
        local fx, fz = scene.g.get(forward, "x"), scene.g.get(forward, "z")
        if fx * fx + fz * fz < 1e-6 then return 0 end
        return math.atan(fx, fz) * degrees
    end)
    return ok and yaw or 0
end

local function mouse_position(state, g)
    if state.mouse_api ~= "legacy" then
        local ok, x, y = pcall(function()
            state.mouse_class = state.mouse_class or g.find("UnityEngine.InputSystem", "Mouse")
            if not state.mouse_class then return end
            local mouse = g.invoke(state.mouse_class, "get_current", none)
            local control = mouse and g.invoke(mouse, "get_position", none)
            if not control then return end
            local pos = g.invoke(control, "ReadValueAsObject", none)
            if pos then return g.get(pos, "x"), g.get(pos, "y") end
        end)
        if ok and type(x) == "number" and type(y) == "number" then
            state.mouse_api = "input_system"
            return x, y
        end
    end
    if state.mouse_api ~= "input_system" then
        local ok, x, y = pcall(function()
            state.legacy_input = state.legacy_input or g.find("UnityEngine", "Input")
            if not state.legacy_input then return end
            local pos = g.invoke(state.legacy_input, "get_mousePosition", none)
            if pos then return g.get(pos, "x"), g.get(pos, "y") end
        end)
        if ok and type(x) == "number" and type(y) == "number" then
            state.mouse_api = "legacy"
            return x, y
        end
    end
end

local function screen_to_local(state, g, layer, sx, sy)
    state.screen = state.screen or g.find("UnityEngine", "Screen")
    if state.screen then
        local width = g.invoke(state.screen, "get_width", none)
        local height = g.invoke(state.screen, "get_height", none)
        if width and height and (sx < 0 or sx > width or sy < 0 or sy > height) then
            return nil
        end
    end
    state.canvas_type = state.canvas_type or g.reflection_type(assert(g.find("UnityEngine", "Canvas")))
    local layer_go = g.invoke(layer, "get_gameObject", none)
    local canvas = layer_go and g.invoke(layer_go, "GetComponentInParent", type_arg, state.canvas_type)
    local root = is_unity_alive(state, g, canvas) and g.invoke(canvas, "get_rootCanvas", none) or canvas
    local cam
    if is_unity_alive(state, g, root) then
        local render_mode = g.invoke(root, "get_renderMode", none)
        if render_mode and render_mode ~= 0 then
            local world_cam = g.invoke(root, "get_worldCamera", none)
            if is_unity_alive(state, g, world_cam) then cam = world_cam end
        end
    end

    local p0 = g.invoke(layer, "get_position", none)
    local n = g.invoke(layer, "get_forward", none)
    local p0x, p0y, p0z = g.get(p0, "x"), g.get(p0, "y"), g.get(p0, "z")
    local nx, ny, nz = g.get(n, "x"), g.get(n, "y"), g.get(n, "z")

    local rox, roy, roz, rdx, rdy, rdz
    if cam then
        local ray = g.invoke(cam, "ScreenPointToRay", vector3_arg, vector(state, g, sx, sy, 0))
        local ro = g.invoke(ray, "get_origin", none)
        local rd = g.invoke(ray, "get_direction", none)
        rox, roy, roz = g.get(ro, "x"), g.get(ro, "y"), g.get(ro, "z")
        rdx, rdy, rdz = g.get(rd, "x"), g.get(rd, "y"), g.get(rd, "z")
    else
        rox, roy, roz = sx, sy, 0
        rdx, rdy, rdz = 0, 0, 1
    end

    local denom = rdx * nx + rdy * ny + rdz * nz
    if math.abs(denom) < 1e-6 then return nil end
    local t = ((p0x - rox) * nx + (p0y - roy) * ny + (p0z - roz) * nz) / denom
    if cam and t <= 0 then return nil end

    local hit = vector(state, g, rox + rdx * t, roy + rdy * t, roz + rdz * t)
    local local_pt = g.invoke(layer, "InverseTransformPoint", vector3_arg, hit)
    return g.get(local_pt, "x"), g.get(local_pt, "y")
end

local function local_to_world(state, g, data, lx, ly)
    local p0 = g.invoke(data, "WorldToLocal", vector3_arg, vector(state, g, 0, 0, 0))
    local px = g.invoke(data, "WorldToLocal", vector3_arg, vector(state, g, invert_step, 0, 0))
    local pz = g.invoke(data, "WorldToLocal", vector3_arg, vector(state, g, 0, 0, invert_step))
    local p0x, p0y = g.get(p0, "x"), g.get(p0, "y")
    local a = (g.get(px, "x") - p0x) / invert_step
    local c = (g.get(px, "y") - p0y) / invert_step
    local b = (g.get(pz, "x") - p0x) / invert_step
    local d = (g.get(pz, "y") - p0y) / invert_step
    local det = a * d - b * c
    if math.abs(det) < 1e-9 then return nil end
    local dx, dy = lx - p0x, ly - p0y
    local wx = (d * dx - b * dy) / det
    local wz = (-c * dx + a * dy) / det
    if wx ~= wx or wz ~= wz or math.abs(wx) > 1e6 or math.abs(wz) > 1e6 then return nil end
    local check = g.invoke(data, "WorldToLocal", vector3_arg, vector(state, g, wx, 0, wz))
    if math.abs(g.get(check, "x") - lx) > 2 or math.abs(g.get(check, "y") - ly) > 2 then
        return nil
    end
    return wx, wz
end

local function estimate_y(scene, wx, wz)
    local g = scene.g
    local best_y, best_d2 = 0, math.huge
    local pos = world.player(scene)
    if pos then
        local px, py, pz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
        best_y, best_d2 = py, (px - wx)^2 + (pz - wz)^2
    end
    local function consider(x, y, z)
        if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return end
        local d2 = (x - wx)^2 + (z - wz)^2
        if d2 < best_d2 then best_y, best_d2 = y, d2 end
    end
    if scene.units then
        for _, target in pairs(scene.units) do consider(target.x, target.y, target.z) end
    end
    local map_stars = stars[scene.map_id]
    if map_stars then
        for _, row in ipairs(map_stars) do consider(row[2], row[3], row[4]) end
    end
    local map_points = exploration_points[scene.map_id]
    if map_points then
        for _, list in pairs(map_points) do
            for _, row in ipairs(list) do consider(row[2], row[3], row[4]) end
        end
    end
    return best_y
end

local function surface_masks(state, g)
    if state.ground_mask then return state.ground_mask, state.water_mask end
    local layers = g.find("UnityEngine", "LayerMask")
    local mask = 0
    if layers then
        for _, name in ipairs({"Default", "Terrain", "Brush", "Home"}) do
            local layer = g.invoke(layers, "NameToLayer", str_arg, name)
            if layer and layer >= 0 then mask = mask | (1 << layer) end
        end
        local water = g.invoke(layers, "NameToLayer", str_arg, "Water")
        state.water_mask = water and water >= 0 and (1 << water) or 0
    else
        state.water_mask = 0
    end
    state.ground_mask = mask
    return state.ground_mask, state.water_mask
end

local function is_puzzle_ceiling(g, hit)
    local collider = g.invoke(hit, "get_collider", none)
    if not collider or g.invoke(collider, "get_name", none) ~= "Cube" then return false end
    local transform = g.invoke(collider, "get_transform", none)
    local parent = transform and g.invoke(transform, "get_parent", none)
    if not parent or g.invoke(parent, "get_name", none) ~= "[Puzzle]" then return false end
    local group = g.invoke(parent, "get_parent", none)
    if not group or g.invoke(group, "get_name", none) ~= "[GPO]" then return false end

    -- The Default-layer puzzle ceiling spans 2000 m in both horizontal directions.
    local bounds = g.invoke(collider, "get_bounds", none)
    local size = g.invoke(bounds, "get_size", none)
    return g.get(size, "x") >= 1000 and g.get(size, "z") >= 1000 and g.get(size, "y") <= 10
end

local function find_surface(state, scene, wx, wz, est_y)
    local g = scene.g
    state.physics = state.physics or g.find("UnityEngine", "Physics")
    if not state.physics then return nil end
    state.down = state.down or vector(state, g, 0, -1, 0)
    local ground_mask, water_mask = surface_masks(state, g)
    local top_y = math.max(1000, (est_y or 0) + 500)
    local distance = top_y + 1000
    local origin = vector(state, g, wx, top_y, wz)

    local best_walkable, best_any
    if ground_mask ~= 0 then
        local hits = g.invoke(state.physics, "RaycastAll", ray_args, origin, state.down, distance, ground_mask, 1)
        local count = hits and g.invoke(hits, "get_Length", none) or 0
        for i = 0, count - 1 do
            local hit = g.invoke(hits, "GetValue", int_arg, i)
            local pt = g.invoke(hit, "get_point", none)
            local normal = g.invoke(hit, "get_normal", none)
            local y, ny = g.get(pt, "y"), g.get(normal, "y")
            local walkable = ny >= 0.5 and (not best_walkable or y > best_walkable)
            local highest = not best_any or y > best_any
            if (walkable or highest) and not is_puzzle_ceiling(g, hit) then
                if walkable then best_walkable = y end
                if highest then best_any = y end
            end
        end
    end

    local best_water
    if water_mask ~= 0 then
        local hits = g.invoke(state.physics, "RaycastAll", ray_args, origin, state.down, distance, water_mask, 2)
        local count = hits and g.invoke(hits, "get_Length", none) or 0
        for i = 0, count - 1 do
            local hit = g.invoke(hits, "GetValue", int_arg, i)
            local pt = g.invoke(hit, "get_point", none)
            local y = g.get(pt, "y")
            if not best_water or y > best_water then best_water = y end
        end
    end

    local ground_y = best_walkable or best_any
    if ground_y and best_water then
        return best_water > ground_y and (best_water + water_lift) or (ground_y + surface_lift)
    elseif ground_y then
        return ground_y + surface_lift
    elseif best_water then
        return best_water + water_lift
    end
end

local function close_big_map(state, g)
    pcall(run_game_lua, state, g, [[
if L_UI and L_UI:checkPageOpen("pageBigMap") then L_UI:close("pageBigMap") end
return true
]], "@Collectibles/map-teleport-close")
end

local function make_transfer_callback(state, g)
    local ok, callback, done = pcall(function()
        local cb, values = run_game_lua(state, g, [[
local done = CS.System.Array.CreateInstance(typeof(CS.System.Boolean), 1)
return CS.System.Action(function() done:SetValue(true, 0) end), done
]], "@Collectibles/map-teleport-done")
        return cb, values and g.invoke(values, "GetValue", int_arg, 1)
    end)
    if ok and callback and done then
        return callback, function() return g.invoke(done, "GetValue", int_arg, 0) == true end
    end
end

local function dispatch_transfer(state, ctx, scene, y, grounded)
    local active = state.active
    local g = scene.g
    release_probe(state, ctx)
    if world.map_id(scene) ~= active.map_id then
        state.active = nil
        release_lock(state, ctx, g)
        return
    end
    local manager = g.invoke(scene.world, "get_positionMgr", none)
    if not manager then
        state.active = nil
        release_lock(state, ctx, g)
        set_message(state, "大地图传送 · 找不到角色传送接口", message_duration)
        return
    end
    local callback, is_done = make_transfer_callback(state, g)
    local position = vector(state, g, active.x, y, active.z)
    local angles = vector(state, g, 0, active.yaw, 0)
    g.invoke(manager, "ClientTransferStartFlow", transfer_args, position, angles, callback)
    active.stage = "transfer"
    active.elapsed = 0
    active.y = y
    active.grounded = grounded
    active.transfer_done = is_done
    ctx.log(("大地图传送 · 坐标 (%.1f, %.1f, %.1f)"):format(active.x, y, active.z))
    set_message(state, ("大地图传送 · 正在传送至 (%.0f, %.0f, %.0f)"):format(active.x, y, active.z))
end

local function snap_to_surface(state, scene, x, y, z, yaw)
    local g = scene.g
    local pos, mounted = world.player(scene)
    if not pos then return false end
    local px, py, pz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
    local dx, dz = px - x, pz - z
    if dx * dx + dz * dz > 256 then return false end
    if math.abs(py - y) <= 1.5 then return true end
    if not mounted then
        local tr = control_transform(scene)
        if tr then
            state.quaternion = state.quaternion or g.find("UnityEngine", "Quaternion")
            local rot = g.invoke(state.quaternion, "Euler", single3, 0, yaw, 0)
            g.invoke(tr, "SetPositionAndRotation", pose_args, vector(state, g, x, y, z), rot)
            return true
        end
    end
    local manager = g.invoke(scene.world, "get_positionMgr", none)
    if manager then
        g.invoke(manager, "ClientTransferStartFlow", transfer_args,
            vector(state, g, x, y, z), vector(state, g, 0, yaw, 0), nil)
        return true
    end
    return false
end

local function begin_teleport(state, ctx, scene, wx, wz)
    local g = scene.g
    local locked, lock_err = acquire_lock(state, g)
    if not locked then
        local owner = tostring(lock_err):match("^busy:(.+)$") or tostring(lock_err)
        set_message(state, "大地图传送 · 其他模组正在传送（" .. owner .. "）", message_duration)
        if ctx and ctx.log then ctx.log("大地图传送 · 未获取共享传送锁: " .. owner) end
        return
    end
    state.lock_held = true
    local est_y = estimate_y(scene, wx, wz)
    local yaw = current_yaw(scene)
    state.active = {stage = "probe", map_id = scene.map_id, x = wx, z = wz, est_y = est_y, yaw = yaw, elapsed = 0}
    close_big_map(state, g)

    local ok, release, ready = pcall(placement.preload_terrain, scene, {x = wx, y = est_y, z = wz})
    if ok and release then
        state.active.probe_release = release
        state.active.probe_ready = ready
        set_message(state, "大地图传送 · 正在检测目标地面...")
        return
    end

    local y = find_surface(state, scene, wx, wz, est_y)
    if y then
        dispatch_transfer(state, ctx, scene, y, true)
    else
        dispatch_transfer(state, ctx, scene, est_y + fallback_lift, false)
    end
end

local function step_active(state, ctx, scene, dt)
    local active = state.active
    if not active then
        release_lock(state, ctx, nil)
        return
    end
    local active_g = (scene and scene.g) or (ctx and ctx.game)
    if state.lock_held and active_g and lock_owner(state, active_g) ~= LOCK_OWNER then
        release_probe(state, ctx)
        state.active = nil
        state.lock_held = false
        set_message(state, nil)
        return
    end
    if scene then
        local current_map = world.map_id(scene)
        if current_map and current_map > 0 and current_map ~= active.map_id then
            release_probe(state, ctx)
            state.active = nil
            release_lock(state, ctx, active_g)
            set_message(state, nil)
            return
        end
    elseif active.stage == "probe" then
        release_probe(state, ctx)
        state.active = nil
        release_lock(state, ctx, active_g)
        set_message(state, nil)
        return
    end
    active.elapsed = active.elapsed + dt

    if active.stage == "probe" then
        local ready = not active.probe_ready or active.probe_ready()
        if ready then
            local y = find_surface(state, scene, active.x, active.z, active.est_y)
            if y then
                dispatch_transfer(state, ctx, scene, y, true)
                return
            end
            active.ready_elapsed = (active.ready_elapsed or 0) + dt
            if active.ready_elapsed >= probe_grace then
                dispatch_transfer(state, ctx, scene, active.est_y + fallback_lift, false)
                return
            end
        elseif active.elapsed >= probe_timeout then
            local y = find_surface(state, scene, active.x, active.z, active.est_y)
            dispatch_transfer(state, ctx, scene, y or (active.est_y + fallback_lift), y ~= nil)
            return
        end
        return
    end

    if active.stage == "transfer" then
        local finished = (active.transfer_done and active.transfer_done())
            or (not active.transfer_done and active.elapsed >= 0.5 and scene and scene.mode == "world")
        if finished then
            if active.grounded then
                set_message(state, ("大地图传送 · 已传送至 (%.0f, %.0f, %.0f)"):format(active.x, active.y, active.z),
                    message_duration)
                state.active = nil
                release_lock(state, ctx, active_g)
            else
                active.stage = "settle"
                active.elapsed = 0
            end
            return
        end
        if active.elapsed >= transfer_timeout then
            state.active = nil
            release_lock(state, ctx, active_g)
            set_message(state, "大地图传送 · 等待传送完成超时", message_duration)
        end
        return
    end

    if active.stage == "settle" then
        if scene and scene.mode == "world" and ctx.world_ready() then
            local y = find_surface(state, scene, active.x, active.z, active.y)
            if y then
                snap_to_surface(state, scene, active.x, y, active.z, active.yaw)
                set_message(state, ("大地图传送 · 已传送至 (%.0f, %.0f, %.0f)"):format(active.x, y, active.z),
                    message_duration)
                state.active = nil
                release_lock(state, ctx, active_g)
                return
            end
        end
        if active.elapsed >= settle_timeout then
            set_message(state, ("大地图传送 · 已传送至 (%.0f, %.0f, %.0f)"):format(active.x, active.y, active.z),
                message_duration)
            state.active = nil
            release_lock(state, ctx, active_g)
        end
    end
end

local function handle_click(state, ctx, scene)
    local g = scene.g
    if not is_focused(state, g) or is_typing(state, g) or is_tip_open(scene) or is_reviving(scene) then
        return
    end
    local page = run_game_lua(state, g, 'return C_UIMgr.GetPage("pageBigMap")', "@Collectibles/map-teleport-page")
    local data = page and g.get(page, "mapData")
    local layer = page and g.get(page, "m_entityNode")
    if not data or not layer then return end
    local scale = g.invoke(data, "get_imgScale", none)
    if not scale or scale <= 0 then return end
    if g.get(data, "sceneId") ~= scene.map_id then
        set_message(state, "大地图传送 · 仅支持当前地图内传送", message_duration)
        ctx.log("大地图传送 · 大地图显示的场景与当前所在地图不一致，已忽略")
        return
    end
    local sx, sy = mouse_position(state, g)
    if not sx or not sy then return end
    local lx, ly = screen_to_local(state, g, layer, sx, sy)
    if not lx or not ly then return end
    local wx, wz = local_to_world(state, g, data, lx, ly)
    if not wx or not wz then return end
    begin_teleport(state, ctx, scene, wx, wz)
end

function M.update(state, ctx, scene, dt, enabled, busy)
    if not state then return end
    state.clock = (state.clock or 0) + (dt or 0)
    if state.message_until and state.clock >= state.message_until then
        state.message, state.message_until = nil, nil
    end

    if not enabled then
        if state.active then
            release_probe(state, ctx)
            state.active = nil
            set_message(state, nil)
        end
        release_lock(state, ctx, nil)
        state.in_map = false
        state.left_down = false
        return
    end

    local left_down = ctx.key_down and ctx.key_down(VK_LBUTTON) == true or false

    if state.active then
        state.left_down = left_down
        state.in_map = false
        step_active(state, ctx, scene, dt or 0)
        return
    end

    if busy or not scene or not scene.map_id or scene.map_id <= 0 or scene.mode ~= "map" or not ctx.world_ready() then
        state.in_map = false
        state.left_down = left_down
        return
    end

    if not ctx.key_down then return end

    if not state.in_map then
        state.in_map = true
        state.left_down = left_down
        return
    end

    local clicked = left_down and not state.left_down
    state.left_down = left_down
    if not clicked then return end

    local alt_down = ctx.key_down(VK_MENU) == true
    local ctrl_down = ctx.key_down(VK_CONTROL) == true
    local shift_down = ctx.key_down(VK_SHIFT) == true
    if not alt_down or ctrl_down or shift_down then return end

    handle_click(state, ctx, scene)
end

return M
