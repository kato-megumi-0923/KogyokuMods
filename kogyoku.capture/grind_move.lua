local world = require("grind_world")
local targets = require("grind_targets")
local M = {}
local direct_move_range = 500
M.direct_move_range = direct_move_range
function M.should_teleport(distance_sq, swimming, force_transfer)
    return swimming == true or force_transfer == true
        or (type(distance_sq) == "number" and distance_sq > direct_move_range * direct_move_range)
end
local none, single3 = {}, {"System.Single", "System.Single", "System.Single"}
local pi, degrees = math.pi, 180 / math.pi
local attack_standoff, attack_min_distance, attack_max_distance = 0.5, 0.4, 2
local elemental_standoff, elemental_outer_standoff, elemental_inner_standoff = 8, 10, 6
local elemental_min_distance, elemental_max_distance = 5.5, 12
local tool_direct_range = 4
local tool_buttons = {[67] = true, [320] = true}
local landing_lift, foot_radius, body_radius, body_height, slope_clearance = 0.2, 0.4, 0.45, 1.75, 0.12
-- CharacterMovement._slopeLimit is 50 deg (_minSlopeLimit ~= 0.6427); landing on
-- steeper surfaces (< 0.65) immediately slides the character down the cliff.
local min_slope = 0.65
local max_wade_depth, water_ray_height, shallow_water_penalty = 0.75, 20, 4
local shell_ray_height, nav_override_radius, nav_override_dy = 200, 0.6, 0.35
local avoid_landing_radius = 1.5
local samples_per_tick = 4
local ray_args = {"UnityEngine.Vector3", "UnityEngine.Vector3", "System.Single", "System.Int32",
                  "UnityEngine.QueryTriggerInteraction"}
local ray_nonalloc_args = {"UnityEngine.Vector3", "UnityEngine.Vector3", "UnityEngine.RaycastHit[]",
                           "System.Single", "System.Int32", "UnityEngine.QueryTriggerInteraction"}
local sphere_args = {"UnityEngine.Vector3", "System.Single", "UnityEngine.Vector3", "System.Single",
                     "System.Int32", "UnityEngine.QueryTriggerInteraction"}
local sphere_nonalloc_args = {"UnityEngine.Vector3", "System.Single", "UnityEngine.Vector3",
                              "UnityEngine.RaycastHit[]", "System.Single", "System.Int32",
                              "UnityEngine.QueryTriggerInteraction"}
local ray_buf_size = 32
local approach_offsets = {0, 45, -45, 90, -90, 180}
local gather_offsets = {0, 45, -45, 90, -90, 135, -135, 180}
local gather_half_offsets = {22.5, -22.5, 67.5, -67.5, 112.5, -112.5, 157.5, -157.5}
local narrow_gather_offsets = {0, 22.5, 45, 67.5, 90, 112.5, 135, 157.5,
                               180, 202.5, 225, 247.5, 270, 292.5, 315, 337.5}

local function vector(scene, x, y, z)
    scene.collect_vector = scene.collect_vector or scene.g.find("UnityEngine", "Vector3")
    return scene.g.new(scene.collect_vector, single3, x, y, z)
end

local function xyz(scene, pos, fallback)
    if not pos then return {x = fallback.x, y = fallback.y, z = fallback.z} end
    return {x = scene.g.get(pos, "x"), y = scene.g.get(pos, "y"), z = scene.g.get(pos, "z")}
end

local function ground_mask(scene, ignore)
    local g, mask = scene.g, 0
    if not scene.collect_ground_mask then
        local layers = g.find("UnityEngine", "LayerMask")
        local shell = 0
        -- Water, characters and air walls are not standing surfaces.
        for _, name in ipairs({"Default", "Terrain", "Brush", "Home"}) do
            local layer = g.invoke(layers, "NameToLayer", {"System.String"}, name)
            if layer and layer >= 0 then
                local bit = 1 << layer
                mask = mask | bit
                if name == "Brush" then
                    scene.collect_brush_layer = bit
                else
                    shell = shell | bit
                end
            end
        end
        scene.collect_ground_mask = mask
        scene.collect_shell_mask = shell
        scene.collect_brush_layer = scene.collect_brush_layer or 0
        local unit_layer = g.invoke(layers, "NameToLayer", {"System.String"}, "WorldUnit")
        scene.collect_world_unit_layer = unit_layer and unit_layer >= 0 and (1 << unit_layer) or 0
    end
    mask = scene.collect_ground_mask
    -- Nests/platform props can also support the character. Include those only
    -- when the target's own egg/chest colliders can be excluded by hierarchy.
    if ignore then mask = mask | (scene.collect_world_unit_layer or 0) end
    return mask
end

local function standing_space(scene, x, y, z)
    local g, physics = scene.g, scene.collect_physics
    if not scene.collect_obstacles then
        local layers = g.find("UnityEngine", "LayerMask")
        local mask = 0
        -- Exclude Brush and Character so foliage does not reject valid walkable landings.
        for _, name in ipairs({"Default", "Terrain", "Home", "WorldUnit", "AirWall"}) do
            local layer = g.invoke(layers, "NameToLayer", {"System.String"}, name)
            if layer and layer >= 0 then mask = mask | (1 << layer) end
        end
        scene.collect_obstacles = mask
        local water = g.invoke(layers, "NameToLayer", {"System.String"}, "Water")
        scene.collect_water = water and water >= 0 and (1 << water) or 0
    end
    local lower = vector(scene, x, y + body_radius + slope_clearance, z)
    local upper = vector(scene, x, y + body_height - body_radius, z)
    if g.invoke(physics, "CheckCapsule", ray_args, lower, upper, body_radius, scene.collect_obstacles, 1) then
        return false
    end
    local water = scene.collect_water
    if water == 0 then return true, false end
    -- Allow shallow wadeable water up to max_wade_depth while still rejecting
    -- deep/swimming water volumes and surfaces above the wade line.
    local swim_y = y - landing_lift + max_wade_depth
    local water_lower = vector(scene, x, swim_y + body_radius, z)
    if g.invoke(physics, "CheckCapsule", ray_args, water_lower, upper, body_radius, water, 2) then
        return false
    end
    local ray_origin = vector(scene, x, y + water_ray_height, z)
    if g.invoke(physics, "Raycast", ray_args, ray_origin, scene.collect_down,
        water_ray_height + landing_lift - max_wade_depth, water, 2) then
        return false
    end
    local wet = g.invoke(physics, "Raycast", ray_args, ray_origin, scene.collect_down,
        water_ray_height + landing_lift, water, 2) == true
    return true, wet
end

local function get_ray_buffer(scene)
    if scene.collect_ray_nonalloc == false then return nil end
    if scene.collect_ray_buf then return scene.collect_ray_buf end
    local g = scene.g
    if not g or not g.reflection_type then
        scene.collect_ray_nonalloc = false
        return nil
    end
    local ok, buf = pcall(function()
        local arr_cls = g.find("System", "Array")
        local hit_cls = g.find("UnityEngine", "RaycastHit")
        if not arr_cls or not hit_cls then return nil end
        local hit_type = g.reflection_type(hit_cls)
        if not hit_type then return nil end
        return g.invoke(arr_cls, "CreateInstance", {"System.Type", "System.Int32"}, hit_type, ray_buf_size)
    end)
    if ok and buf then
        scene.collect_ray_buf = buf
        scene.collect_ray_nonalloc = true
        return buf
    end
    scene.collect_ray_nonalloc = false
    return nil
end

local function raycast_hits(scene, origin, length, mask, trigger, direction)
    local g = scene.g
    local dir = direction or scene.collect_down
    local buf = get_ray_buffer(scene)
    if buf then
        local ok, count = pcall(g.invoke, scene.collect_physics, "RaycastNonAlloc", ray_nonalloc_args,
            origin, dir, buf, length, mask, trigger)
        if ok and type(count) == "number" then
            if count < ray_buf_size then
                return buf, count
            end
            -- Buffer filled completely: fall back to RaycastAll for this ray so no hits are truncated.
        else
            scene.collect_ray_nonalloc = false
            scene.collect_ray_buf = nil
        end
    end
    local hits = g.invoke(scene.collect_physics, "RaycastAll", ray_args,
        origin, dir, length, mask, trigger)
    return hits, hits and g.invoke(hits, "get_Length", none) or 0
end

local function spherecast_hits(scene, origin, radius, length, mask, trigger)
    if scene.collect_no_spherecast then return nil, nil end
    local g = scene.g
    local buf = get_ray_buffer(scene)
    if buf and scene.collect_sphere_nonalloc ~= false then
        local ok, count = pcall(g.invoke, scene.collect_physics, "SphereCastNonAlloc", sphere_nonalloc_args,
            origin, radius, scene.collect_down, buf, length, mask, trigger)
        if ok and type(count) == "number" then
            scene.collect_sphere_nonalloc = true
            if count < ray_buf_size then return buf, count end
        else
            scene.collect_sphere_nonalloc = false
        end
    end
    local ok, hits = pcall(g.invoke, scene.collect_physics, "SphereCastAll", sphere_args,
        origin, radius, scene.collect_down, length, mask, trigger)
    if not ok then
        scene.collect_no_spherecast = true
        return nil, nil
    end
    return hits, hits and g.invoke(hits, "get_Length", none) or 0
end

local function is_own_collider(g, col, ignore)
    if not (ignore and col) then return false end
    local tr = g.invoke(col, "get_transform", none)
    return tr ~= nil and g.invoke(tr, "IsChildOf", {"UnityEngine.Transform"}, ignore) == true
end

local function shell_collider_id(scene, col, smask)
    if not col or smask == 0 then return nil end
    local g = scene.g
    local ok_go, go = pcall(g.invoke, col, "get_gameObject", none)
    if not ok_go or not go then return nil end
    local ok_l, layer = pcall(g.invoke, go, "get_layer", none)
    if not ok_l or type(layer) ~= "number" or layer < 0 or ((1 << layer) & smask) == 0 then return nil end
    local ok_id, id = pcall(g.invoke, col, "GetInstanceID", none)
    return (ok_id and id ~= nil) and id or nil
end

local function navmesh_supports(scene, x, y, z, ceiling_y)
    local g = scene.g
    if not g or not g.find then return false end
    if scene.collect_astar == nil then
        local ok_a, cls = pcall(g.find, "", "AstarPath")
        if not ok_a or not cls then
            ok_a, cls = pcall(g.find, "Pathfinding", "AstarPath")
        end
        scene.collect_astar = (ok_a and cls) or false
    end
    local astar = scene.collect_astar
    if not astar then return false end
    local ok_act, active = pcall(g.get, astar, "active")
    if not ok_act or not active then return false end
    local ok_n, info = pcall(g.invoke, active, "GetNearest", {"UnityEngine.Vector3"}, vector(scene, x, y, z))
    if not ok_n or not info then return false end
    local ok_nd, node = pcall(g.get, info, "node")
    local ok_np, np = pcall(g.get, info, "position")
    if not (ok_nd and node and ok_np and np) then return false end
    local ok_w, walkable = pcall(g.invoke, node, "get_Walkable", none)
    if not ok_w or walkable ~= true then return false end
    local dx, dz = g.get(np, "x") - x, g.get(np, "z") - z
    local ny = g.get(np, "y")
    local dy = math.abs(ny - y)
    local ok_i, index = pcall(g.invoke, node, "get_GraphIndex", none)
    if ok_i and index == 3 then return false end
    return dx * dx + dz * dz <= nav_override_radius^2 and dy <= nav_override_dy
        and dy < math.abs(ny - ceiling_y)
end

-- Overlapping rock/cliff MeshColliders are non-convex single-sided hollow shells with
-- Physics.queriesHitBackfaces == false, so CheckCapsule returns false inside them unless
-- touching a triangle. For any closed shell above ground_y, an outside point has matching
-- downward entry (ny > 0) and upward exit (ny < 0) hits; an enclosed point has more entries
-- than exits. A single-sided roof/awning with full headroom is exempted only when the baked
-- AstarPath navmesh confirms a walkable node directly on ground_y.
local function enclosed_by_shell(scene, x, ground_y, z, top_y, all_upward)
    local smask = scene.collect_shell_mask or 0
    if smask == 0 or not all_upward or #all_upward == 0 then return false, false end
    local probe_y = ground_y + 0.05
    local counts, min_by_id
    for i = 1, #all_upward do
        local entry = all_upward[i]
        if entry.y > probe_y and entry.col then
            local id = shell_collider_id(scene, entry.col, smask)
            if id then
                counts = counts or {}
                min_by_id = min_by_id or {}
                if not (entry.short and counts[id]) then counts[id] = (counts[id] or 0) + 1 end
                if not min_by_id[id] or entry.y < min_by_id[id] then
                    min_by_id[id] = entry.y
                end
            end
        end
    end
    if not counts then return false, false end
    local up_len = top_y - probe_y
    if up_len <= 0.1 then return false, false end
    local g = scene.g
    scene.collect_up = scene.collect_up or vector(scene, 0, 1, 0)
    local up_hits, up_count = raycast_hits(scene, vector(scene, x, probe_y, z), up_len, smask, 1, scene.collect_up)
    for i = 0, up_count - 1 do
        local hit = g.invoke(up_hits, "GetValue", {"System.Int32"}, i)
        local normal = g.invoke(hit, "get_normal", none)
        if g.get(normal, "y") < -0.01 then
            local ok_c, col = pcall(g.invoke, hit, "get_collider", none)
            if ok_c and col then
                local ok_id, id = pcall(g.invoke, col, "GetInstanceID", none)
                if ok_id and id and counts[id] then
                    counts[id] = counts[id] - 1
                end
            end
        end
    end
    local min_enclosed_y
    for id, cnt in pairs(counts) do
        if cnt > 0 and (not min_enclosed_y or min_by_id[id] < min_enclosed_y) then
            min_enclosed_y = min_by_id[id]
        end
    end
    if not min_enclosed_y then return false, true end
    if min_enclosed_y >= ground_y + body_height
        and navmesh_supports(scene, x, ground_y, z, min_enclosed_y) then
        return false, true
    end
    return true, true
end

-- Verify the player's actual 0.40 m foot sphere contacts a walkable surface rather than
-- catching on an unwalkable steep lip/wall (ny < 0.65) or hanging off a cliff edge.
local function foot_surface_walkable(scene, x, ground_y, z, mask, ignore)
    local g = scene.g
    local solid_mask = mask & ~(scene.collect_brush_layer or 0)
    if solid_mask == 0 then return true end
    local origin_y = ground_y + landing_lift + foot_radius + slope_clearance
    local hits, count = spherecast_hits(scene, vector(scene, x, origin_y, z), foot_radius, 0.85, solid_mask, 1)
    if count == nil then return true end
    if count == 0 then return false end
    local best_d, best_ny, best_py, walkable_d
    for i = 0, count - 1 do
        local hit = g.invoke(hits, "GetValue", {"System.Int32"}, i)
        local own = ignore and is_own_collider(g, g.invoke(hit, "get_collider", none), ignore)
        if not own then
            local d = g.invoke(hit, "get_distance", none)
            if type(d) == "number" and d > 0 then
                local ny = g.get(g.invoke(hit, "get_normal", none), "y")
                local py = g.get(g.invoke(hit, "get_point", none), "y")
                if not best_d or d < best_d then
                    best_d, best_ny, best_py = d, ny, py
                end
                if ny >= min_slope and (not walkable_d or d < walkable_d) then
                    walkable_d = d
                end
            end
        end
    end
    if not best_d or best_ny >= min_slope then return true end
    if best_py > ground_y + landing_lift then return false end
    return walkable_d ~= nil and walkable_d <= best_d + 0.08
end

local function ground(scene, anchor, x, z, ignore, gather_range, max_above, max_below)
    local g = scene.g
    scene.collect_physics = scene.collect_physics or g.find("UnityEngine", "Physics")
    scene.collect_down = scene.collect_down or vector(scene, 0, -1, 0)
    local mask = ground_mask(scene, ignore)
    local wide = gather_range and gather_range >= elemental_inner_standoff
    local orig_top = max_below and ((max_above or 12) + 3) or (wide and 6 or (gather_range and 3.5 or 3))
    local max_dy = max_below or (wide and 4.5 or (gather_range and math.max(2.0, gather_range) or 1.25))
    local above_limit = max_above or (gather_range and math.max(1.4, gather_range * 0.48) or 1.25)
    local max_above_dy = max_below and (max_above or 12) or (wide and 4.5 or (gather_range and math.min(max_dy, above_limit) or 1.25))
    -- 先贴目标发短射线找地面，再单独发长射线检测上方空壳，避免同一 MeshCollider 山坡遮蔽洞底地面
    local ray_len = max_below and (orig_top + max_dy + 2)
        or (wide and (orig_top + max_dy + 1.5) or (gather_range and (orig_top + max_dy + 0.5) or 4.5))
    local top_y = anchor.y + orig_top
    local hits, count = raycast_hits(scene, vector(scene, x, top_y, z),
        ray_len, mask, gather_range and 1 or 2)
    -- Copy hits out of the shared RaycastNonAlloc buffer before any follow-up upward/sphere casts.
    local candidates, short_upward = {}, nil
    local has_ground = false
    local collect_shell = gather_range and not scene.collect_no_collider
    for i = 0, count - 1 do
        local hit = g.invoke(hits, "GetValue", {"System.Int32"}, i)
        local normal = g.invoke(hit, "get_normal", none)
        local pos = g.invoke(hit, "get_point", none)
        local y, slope = g.get(pos, "y"), g.get(normal, "y")
        if not gather_range or (y >= anchor.y - max_dy - 2 and y <= anchor.y + orig_top) then
            has_ground = true
        end
        local col
        if ignore then
            col = g.invoke(hit, "get_collider", none)
        elseif collect_shell and slope > 0.01 then
            local ok_c, c = pcall(g.invoke, hit, "get_collider", none)
            if ok_c then
                col = c
            else
                scene.collect_no_collider = true
                collect_shell = false
            end
        end
        if not is_own_collider(g, col, ignore) then
            if gather_range and slope > 0.01 and col then
                short_upward = short_upward or {}
                short_upward[#short_upward + 1] = {y = y, col = col, short = true}
            end
            if slope >= min_slope and y >= anchor.y - max_dy and y <= anchor.y + max_above_dy then
                local feet = y + landing_lift
                local within_reach = not gather_range
                    or (x - anchor.x)^2 + (feet - anchor.y)^2 + (z - anchor.z)^2 <= gather_range^2
                if within_reach then
                    local above = y > anchor.y + 0.4 and (y - anchor.y) * 2 or 0
                    local score = math.abs(y - anchor.y) * 3 + above + (1 - slope)
                    candidates[#candidates + 1] = {y = y, feet = feet, score = score}
                end
            end
        end
    end
    if #candidates == 0 then return nil, has_ground, 0 end
    if #candidates > 1 then
        table.sort(candidates, function(a, b) return a.score < b.score end)
    end
    local best
    local extra_rays = 0
    local all_upward
    if collect_shell and short_upward then
        local shell_top = math.max(orig_top, shell_ray_height)
        top_y = anchor.y + shell_top
        local long_hits, long_count = raycast_hits(scene, vector(scene, x, top_y, z),
            ray_len + shell_top - orig_top, mask, 1)
        extra_rays = extra_rays + 1
        all_upward = {}
        for i = 0, long_count - 1 do
            local hit = g.invoke(long_hits, "GetValue", {"System.Int32"}, i)
            local ny = g.get(g.invoke(hit, "get_normal", none), "y")
            if ny > 0.01 then
                local ok, col = pcall(g.invoke, hit, "get_collider", none)
                if ok and col and not is_own_collider(g, col, ignore) then
                    all_upward[#all_upward + 1] = {
                        y = g.get(g.invoke(hit, "get_point", none), "y"), col = col}
                end
            end
        end
        for i = 1, #short_upward do all_upward[#all_upward + 1] = short_upward[i] end
    end
    for i = 1, #candidates do
        local cand = candidates[i]
        if best and cand.score >= best.score then break end
        if gather_range then
            local ok, wet = standing_space(scene, x, cand.feet, z)
            if ok and all_upward then
                local enclosed, cast_up = enclosed_by_shell(scene, x, cand.y, z, top_y, all_upward)
                if cast_up then extra_rays = extra_rays + 1 end
                if enclosed then ok = false end
            end
            if ok and not foot_surface_walkable(scene, x, cand.y, z, mask, ignore) then
                ok = false
            end
            local total_score = cand.score + (wet and shallow_water_penalty or 0)
            if ok and (not best or total_score < best.score) then
                best = {y = cand.feet, score = total_score, wet = wet}
            end
        else
            best = {y = cand.feet, score = cand.score, wet = false}
            break
        end
    end
    return best, has_ground, extra_rays
end

local function preferred_angle(scene, anchor, info, attempt)
    if info.approach_yaw then return info.approach_yaw / degrees, 0, 0, 360 end
    local g = scene.g
    local forward = info.forward and xyz(scene, info.forward)
    local yaw = forward and math.atan(forward.x, forward.z) or 0
    local start, span = info.host_start or 0, info.host_range or 360
    if span > 0 and span < 359.9 then
        local bias = ({0, 0.2, -0.2})[(attempt or 0) % 3 + 1]
        return yaw + (start + span * (0.5 + bias)) / degrees, yaw, start, span
    end
    local player = world.player(scene)
    if player then
        local dx, dz = g.get(player, "x") - anchor.x, g.get(player, "z") - anchor.z
        if dx * dx + dz * dz > 0.01 then yaw = math.atan(dx, dz) end
    end
    return yaw + (attempt or 0) * pi / 2, yaw, 0, 360
end

local function allowed_angle(angle, forward, start, span)
    if span <= 0 or span >= 359.9 then return true end
    local relative = ((angle - forward) * degrees - start) % 360
    return relative <= span
end

local function offset(g, pos, anchor)
    return g.get(pos, "x") - g.get(anchor, "x"), g.get(pos, "y") - g.get(anchor, "y"),
        g.get(pos, "z") - g.get(anchor, "z")
end

function M.in_direct_range(scene, pos, anchor, range)
    if not (pos and anchor and range and range > 0) then return false end
    local dx, dy, dz = offset(scene.g, pos, anchor)
    return dx * dx + dy * dy + dz * dz <= range * range
end

function M.in_elemental_safe_range(scene, pos, anchor, max_range)
    if not pos or not anchor then return false end
    local limit = (max_range and max_range > 0) and max_range or elemental_max_distance
    local dx, dy, dz = offset(scene.g, pos, anchor)
    local horizontal = dx * dx + dz * dz
    return horizontal >= elemental_min_distance^2 and horizontal + dy * dy <= limit * limit
end

function M.in_attack_range(scene, pos, anchor)
    if not pos or not anchor then return false end
    local dx, dy, dz = offset(scene.g, pos, anchor)
    local horizontal = dx * dx + dz * dz
    return horizontal >= attack_min_distance^2 and horizontal + dy * dy <= attack_max_distance^2
end

function M.in_interact_range(scene, pos, info)
    if not (pos and info.pos and info.range and info.range > 0) then return false end
    local dx, dy, dz = offset(scene.g, pos, info.pos)
    if dx * dx + dy * dy + dz * dz > info.range^2 then return false end
    local forward = info.forward and xyz(scene, info.forward)
    local yaw = forward and math.atan(forward.x, forward.z) or 0
    return allowed_angle(math.atan(dx, dz), yaw, info.host_start or 0, info.host_range or 360)
end

function M.plan(scene, target, info, attempt, incremental)
    info = info or {}
    local anchor = xyz(scene, info.pos, target)
    local angle, forward, start, span = preferred_angle(scene, anchor, info, attempt)
    local gather = target.kind == "gather"
    local elemental = gather and target.interact_id == 8002
    local tool = gather and tool_buttons[target.interact_id]
    local default_range = target.kind == "egg" and 1
        or (gather and targets.gather_range(target.interact_id, target.category, target.scale) or 2)
    local range = info.range or default_range
    if range <= 0 then range = default_range end
    local require_ground = gather or info.require_ground
    local landing_range = require_ground and (elemental and math.max(range, elemental_max_distance)
        or (tool and math.max(range, tool_direct_range)
            or (info.attack and math.max(attack_max_distance, range)
                or (gather and math.min(range, 4.5) or range))))
    local max_above = info.max_above or (tool and 2.5 or nil)
    local max_below = info.max_below
    local radius = info.standoff or (elemental and elemental_standoff
        or (info.attack and attack_standoff or math.min(target.kind == "egg" and 0.45 or 1.1, range * 0.55)))
    local best
    local samples, any_ground = 0, false
    local function sample(x, z)
        if incremental and samples >= samples_per_tick then
            samples = 0
            coroutine.yield()
        end
        samples = samples + 1
        local hit, has_ground, extra_rays = ground(scene, anchor, x, z, info.ignore_transform, landing_range, max_above, max_below)
        if extra_rays and extra_rays > 0 then samples = samples + extra_rays end
        if has_ground then any_ground = true end
        if hit and info.accept_position and not info.accept_position(x, hit.y, z) then return nil, has_ground end
        return hit, has_ground
    end
    local function search_ring(distance, offsets, yaw)
        for _, offset in ipairs(offsets) do
            local theta = yaw + offset / degrees
            if allowed_angle(theta, forward, start, span) then
                local x, z = anchor.x + math.sin(theta) * distance, anchor.z + math.cos(theta) * distance
                local hit = sample(x, z)
                if hit then
                    local deviation = math.abs(((theta - angle) * degrees + 180) % 360 - 180)
                    local score = hit.score + deviation / 360
                    if not best or score < best.score then
                        best = {x = x, y = hit.y, z = z, score = score, wet = hit.wet}
                    end
                end
            end
        end
    end
    search_ring(radius, (gather or info.standoff) and gather_offsets or approach_offsets, angle)
    if (not best or best.wet) and info.standoff then
        if info.standoff_rings then
            for _, ring in ipairs(info.standoff_rings) do
                -- A safe wading spot near a Boss beats a distant dry shore.
                if best and (not best.wet or (info.prefer_near and ring > info.prefer_near)) then break end
                if ring ~= radius then search_ring(ring, gather_offsets, angle) end
            end
        end
        if not best and any_ground then search_ring(radius, gather_half_offsets, angle) end
        if not best and any_ground and info.standoff_rings then
            for _, ring in ipairs(info.standoff_rings) do
                if best then break end
                search_ring(ring, gather_half_offsets, angle)
            end
        end
    elseif (not best or best.wet) and elemental then
        search_ring(elemental_outer_standoff, gather_offsets, angle)
        if not best or best.wet then search_ring(elemental_inner_standoff, gather_offsets, angle) end
        if not best and any_ground then search_ring(radius, gather_half_offsets, angle) end
        if not best and any_ground then search_ring(elemental_outer_standoff, gather_half_offsets, angle) end
        if not best and any_ground then search_ring(elemental_inner_standoff, gather_half_offsets, angle) end
    elseif (not best or best.wet) and gather then
        local outer_radius = math.min(landing_range * 0.9, 3.6)
        local mid_radius = outer_radius - radius >= 1.2 and (radius + outer_radius) * 0.5 or nil
        if mid_radius then
            search_ring(mid_radius, gather_offsets, angle)
        end
        if (not best or best.wet) and (not best or outer_radius > radius + 0.2) then
            search_ring(outer_radius, gather_offsets, angle)
        end
        if not best and not info.attack and radius > 0.35 then
            -- A resource on a narrow shelf may have ground only next to its anchor.
            local _, has_ground = sample(anchor.x, anchor.z)
            if has_ground then search_ring(0.35, narrow_gather_offsets, 0) end
        end
        if not best and any_ground then search_ring(radius, gather_half_offsets, angle) end
        if not best and any_ground and mid_radius then search_ring(mid_radius, gather_half_offsets, angle) end
        if not best and any_ground and outer_radius > radius + 0.2 then
            search_ring(outer_radius, gather_half_offsets, angle)
        end
    elseif (not best or best.wet) and info.accept_position then
        search_ring(3.5, gather_offsets, angle)
    elseif not best and not info.attack and not require_ground then
        local hit = sample(anchor.x, anchor.z)
        if hit and (span <= 0 or span >= 359.9) then best = {x = anchor.x, y = hit.y, z = anchor.z} end
    end
    if require_ground and not best then return nil, "unsafe_landing" end
    -- Other targets can start above their anchor, including elevated nests.
    local grounded = best ~= nil
    best = best or {x = anchor.x, y = anchor.y + 2, z = anchor.z}
    local dx, dz = anchor.x - best.x, anchor.z - best.z
    local yaw = dx * dx + dz * dz > 0.0001 and math.atan(dx, dz) or angle + pi
    return {anchor = anchor, position = best, yaw = yaw * degrees, grounded = grounded,
            range = range, landing_range = landing_range, max_above = max_above, max_below = max_below}
end

local function with_avoid_position(info, search)
    local avoid = type(search) == "table" and search.avoid_position
    if not avoid then return info end
    local wrapped = {}
    if info then
        for k, v in pairs(info) do wrapped[k] = v end
    end
    local base_accept = info and info.accept_position
    local min_d2 = (search.avoid_radius or avoid_landing_radius)^2
    wrapped.accept_position = function(x, y, z)
        local dx, dy, dz = x - avoid.x, y - avoid.y, z - avoid.z
        if dx * dx + dy * dy + dz * dz < min_d2 then return false end
        return not base_accept or base_accept(x, y, z)
    end
    return wrapped
end

local function advance_plan(scene, target, info, attempt, search)
    if type(search) ~= "table" then return M.plan(scene, target, info, attempt) end
    local effective = with_avoid_position(info, search)
    if search.plan then
        local plan = search.plan
        search.plan = nil
        local pos = plan.position
        local surface = ground(scene, plan.anchor, pos.x, pos.z, effective and effective.ignore_transform,
            plan.landing_range or plan.range, plan.max_above, plan.max_below)
        if not surface then return nil, "unsafe_landing" end
        pos.y = surface.y
        if effective and effective.accept_position and not effective.accept_position(pos.x, pos.y, pos.z) then
            return nil, "unsafe_landing"
        end
        return plan
    end
    search.thread = search.thread or coroutine.create(function()
        return M.plan(scene, target, effective, attempt, true)
    end)
    local ok, plan, reason = coroutine.resume(search.thread)
    if coroutine.status(search.thread) == "suspended" then return nil, "planning_landing" end
    search.thread = nil
    if not ok then error(plan, 0) end
    if plan then
        -- Let the game publish changes to its interaction list before committing the move.
        search.plan = plan
        return nil, "planning_landing"
    end
    return plan, reason
end

local function control_transform(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_playerMgr", none)
    local player = manager and g.invoke(manager, "get_myPlayerData", none)
    local control = player and g.invoke(player, "GetPlayerMainControl", {"System.Boolean"}, false)
    local entity = control and g.invoke(control, "get_entity", none)
    local data = entity and g.get(entity, "data")
    return data and g.invoke(data, "get_transform", none)
end

function M.short_step_destination(scene)
    local tr, pos = control_transform(scene), world.player(scene)
    if not tr or not pos then return end
    local origin = xyz(scene, pos)
    local forward = xyz(scene, scene.g.invoke(tr, "get_forward", none))
    local yaw = math.atan(forward.x, forward.z)
    for _, offset in ipairs({0, pi, pi / 2, -pi / 2}) do
        local angle = yaw + offset
        local x, z = origin.x + 0.35 * math.sin(angle), origin.z + 0.35 * math.cos(angle)
        local surface = ground(scene, origin, x, z, nil, 0.75)
        if surface and math.abs(surface.y - origin.y) <= 0.4 then
            return vector(scene, x, surface.y, z)
        end
    end
end

local function rotation(scene, yaw)
    return scene.g.invoke(scene.g.find("UnityEngine", "Quaternion"), "Euler", single3, 0, yaw, 0)
end

local function apply_position(scene, tr, plan)
    local pos = plan.position
    scene.g.invoke(tr, "SetPositionAndRotation", {"UnityEngine.Vector3", "UnityEngine.Quaternion"},
        vector(scene, pos.x, pos.y, pos.z), rotation(scene, plan.yaw))
end

local function movement_block(search)
    if type(search) == "table" and search.before_move then return search.before_move() end
end

function M.move(scene, target, info, search)
    if world.map_id(scene) ~= scene.map_id then return end
    local prechecked = false
    if type(search) == "table" and search.plan then
        local blocked = movement_block(search)
        if blocked == "checking_pickups" then return nil, blocked end
        if blocked then
            search.plan = nil
            return nil, blocked
        end
        prechecked = true
    end
    local plan, reason = advance_plan(scene, target, info, 0, search)
    if not plan then return nil, reason end
    local tr = control_transform(scene)
    if not tr then return end
    if not prechecked then
        local blocked = movement_block(search)
        if blocked == "checking_pickups" then search.plan = plan end
        if blocked then return nil, blocked end
    end
    if type(search) == "table" and search.on_move then search.on_move(plan) end
    apply_position(scene, tr, plan)
    return plan
end

function M.approach_nest(scene, recovery, search)
    -- A brief round trip only needs to load the missing member. Its creation
    -- range need not intersect the other member's range or the original landing.
    local missing, center = recovery.missing, recovery.center
    local radius = missing.range and math.min(8, missing.range * 0.75) or 8
    if radius <= 0 then return nil, "unsafe_landing" end
    local function acceptable(x, y, z)
        return (x - missing.x)^2 + (y - missing.y)^2 + (z - missing.z)^2 <= radius^2
            and (x - center.x)^2 + (y - center.y)^2 + (z - center.z)^2 <= recovery.range^2
    end
    return M.move(scene, missing, {require_ground = true, range = radius, standoff = 2.5,
        standoff_rings = {1.1, 4.5, 6.5}, accept_position = acceptable}, search)
end

function M.teleport(scene, target, info, search)
    assert(world.map_id(scene) == scene.map_id, "地图已切换")
    local g = scene.g
    if world.game_loading(g) then return nil, "transfer_in_progress" end
    local plan, reason = advance_plan(scene, target, info, 0, search)
    if not plan then return nil, reason end
    local manager = assert(g.invoke(scene.world, "get_positionMgr", none), "找不到角色传送接口")
    local blocked = movement_block(search)
    if blocked then return nil, blocked end
    local position = vector(scene, plan.position.x, plan.position.y, plan.position.z)
    local angles = vector(scene, 0, plan.yaw, 0)
    local callback, transfer_complete
    if type(search) == "table" then
        if search.transfer_callback then callback, transfer_complete = search.transfer_callback() end
        if search.on_move then search.on_move(plan, transfer_complete) end
    end
    g.invoke(manager, "ClientTransferStartFlow", {"UnityEngine.Vector3", "UnityEngine.Vector3", "System.Action"},
        position, angles, callback)
    pcall(world.track_transfer, scene, plan.position)
    return plan
end

function M.recover_ground(scene, origin, search)
    if world.map_id(scene) ~= scene.map_id then return nil, "map_changed" end
    local anchor = origin
    if not anchor then
        local pos = world.player(scene)
        anchor = pos and xyz(scene, pos) or nil
    end
    if not anchor then return nil, "no_position" end
    local plan_search = type(search) == "table" and search or {}
    if not plan_search.avoid_position then
        plan_search.avoid_position = {x = anchor.x, y = anchor.y, z = anchor.z}
    end
    return M.teleport(scene, anchor, {
        require_ground = true,
        range = 35,
        standoff = 2,
        standoff_rings = {4.5, 8, 14, 24},
        max_above = 30,
        max_below = 40
    }, plan_search)
end

function M.escape_battle(scene, origin, away_from, search)
    if world.map_id(scene) ~= scene.map_id then return nil, "map_changed" end
    local start = origin
    if not start then
        local pos = world.player(scene)
        start = pos and xyz(scene, pos) or nil
    end
    if not start then return nil, "no_position" end
    local threat = away_from or start
    local dx, dz = start.x - threat.x, start.z - threat.z
    local dist = math.sqrt(dx * dx + dz * dz)
    local ux, uz = 1, 0
    if dist > 0.01 then ux, uz = dx / dist, dz / dist end
    local escape_dist = 50
    local min_sep_sq = 40 * 40
    local anchor = {x = threat.x + ux * escape_dist, y = start.y, z = threat.z + uz * escape_dist}
    local plan_search = type(search) == "table" and search or {}
    local info = {
        require_ground = true,
        range = 35,
        standoff = 0.5,
        standoff_rings = {6, 14, 24, 32},
        max_above = 30,
        max_below = 40,
        accept_position = function(x, _, z)
            local ex, ez = x - threat.x, z - threat.z
            return ex * ex + ez * ez >= min_sep_sq
        end
    }
    if plan_search.use_teleport then
        return M.teleport(scene, anchor, info, plan_search)
    end
    return M.move(scene, anchor, info, plan_search)
end

function M.has_terrain_column(scene, target)
    local g = scene and scene.g
    if not g or not g.find then return nil end
    scene.collect_physics = scene.collect_physics or g.find("UnityEngine", "Physics")
    if not scene.collect_physics then return nil end
    scene.collect_down = scene.collect_down or vector(scene, 0, -1, 0)
    local _, count = raycast_hits(scene, vector(scene, target.x, target.y + 40, target.z),
        100, ground_mask(scene, nil), 1)
    return count > 0
end

function M.preload_terrain(scene, target)
    if world.map_id(scene) ~= scene.map_id then return end
    local g = scene.g
    local manager = g.find("Lens.Gameplay.Managers.WorldScene", "WorldSceneManager")
    local pos = vector(scene, target.x, target.y, target.z)
    local function ready()
        return g.invoke(manager, "IsInCollisionArea", {"UnityEngine.Vector3"}, pos)
    end
    if not manager or ready() then return end

    local object = g.find("UnityEngine", "Object")
    local root = g.new(g.find("UnityEngine", "GameObject"), {"System.String"}, "Collectibles terrain probe")
    local probe = g.invoke(root, "get_transform", none)
    local transform_args = {"UnityEngine.Transform"}
    local function release()
        local ok, reason = pcall(g.invoke, manager, "RemoveColliderProbe", transform_args, probe)
        g.invoke(object, "Destroy", {"UnityEngine.Object"}, root)
        if not ok then error(reason) end
    end
    local probe_radius = (target.kind == "kibo" and 35)
        or (target.kind == "gather" and target.interact_id == 8002 and (elemental_outer_standoff + 2))
        or 4
    local ok, reason = pcall(function()
        g.invoke(probe, "set_position", {"UnityEngine.Vector3"}, pos)
        g.invoke(manager, "AddPointColliderProbe", {"UnityEngine.Transform", "System.Single"}, probe, probe_radius)
    end)
    if not ok then
        release()
        error(reason)
    end
    return release, ready
end

function M.adjust(scene, target, info, attempt, search)
    if world.map_id(scene) ~= scene.map_id then return end
    local g = scene.g
    local tr = control_transform(scene)
    if not tr then return end
    local anchor = xyz(scene, info and info.pos, target)
    local pos = g.invoke(tr, "get_position", none)
    local dx, dz = g.get(pos, "x") - anchor.x, g.get(pos, "z") - anchor.z
    -- During a transfer, the old/zero player position can remain visible.
    -- Only adjust inside the loaded target area, onto a confirmed surface.
    if dx * dx + dz * dz > 16 then
        if search then search.thread, search.plan = nil, nil end
        return
    end
    local plan, reason = advance_plan(scene, target, info, attempt, search)
    if not plan or not plan.grounded then return nil, reason end
    local blocked = movement_block(search)
    if blocked then return nil, blocked end
    apply_position(scene, tr, plan)
    return plan
end

function M.face(scene, target, info)
    local g = scene.g
    local anchor = xyz(scene, info and info.pos, target)
    local tr = control_transform(scene)
    if not tr then return false end
    local pos, forward = g.invoke(tr, "get_position", none), g.invoke(tr, "get_forward", none)
    local dx, dz = anchor.x - g.get(pos, "x"), anchor.z - g.get(pos, "z")
    local fx, fz = g.get(forward, "x"), g.get(forward, "z")
    local length = math.sqrt((dx * dx + dz * dz) * (fx * fx + fz * fz))
    if length < 0.001 or (dx * fx + dz * fz) / length >= math.cos(10 / degrees) then return false end
    g.invoke(tr, "set_rotation", {"UnityEngine.Quaternion"}, rotation(scene, math.atan(dx, dz) * degrees))
    return true
end


-- ---- 从 collect_actions 抽离给一键刷怪使用的状态探测、地形检查与传送回调原语 ----
local _int_arg = {"System.Int32"}
local _script_args = {"System.String", "System.String", "XLua.LuaTable"}

local function _player_data(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_playerMgr", none)
    return manager and g.invoke(manager, "get_myPlayerData", none)
end

local function _is_egg_busy(scene)
    local g = scene and scene.g
    if not g or not g.find then return false end
    local egg = g.find("Azur.Gameplay.World", "EggTakeupProcessor")
    if not egg then return false end
    local ok, running = pcall(g.invoke, egg, "get_IsRunning", none)
    return ok and running == true
end

local function _is_swimming(scene, data)
    if not data then return false end
    local ok, swimming = pcall(scene.g.invoke, data, "GetIsSwimming", none)
    return ok and swimming == true
end

local function _is_airborne(scene, data)
    if not data or _is_swimming(scene, data) then return false end
    local g = scene.g
    local ok_m, mounted = pcall(g.invoke, data, "get_isMountMainControl", none)
    if ok_m and mounted == true then return false end
    if _is_egg_busy(scene) then return false end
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

local function _run_game_lua(scene, source, name)
    local g = scene.g
    if not scene.collect_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        scene.collect_env = assert(g.get(g.invoke(manager, "get_PlayerManager", none), "luaEnv"))
    end
    local values = g.invoke(scene.collect_env, "DoString", _script_args, source, name, nil)
    return g.invoke(values, "GetValue", _int_arg, 0), values
end

local _transfer_callback_lua = [[
local done = CS.System.Array.CreateInstance(typeof(CS.System.Boolean), 1)
return CS.System.Action(function() done:SetValue(true, 0) end), done,
       CS.System.Action(function() done:SetValue(false, 0) end)
]]

function M.ready(scene)
    local g, data = scene.g, _player_data(scene)
    if not data then return false, "等待角色" end
    if g.invoke(data, "get_isMountMainControl", none) then return false, "请先下坐骑" end
    if g.invoke(data, "GetIsReviveStatus", none) then return false, "等待角色复活" end
    return true
end

function M.swimming(scene)
    return _is_swimming(scene, _player_data(scene))
end

function M.airborne(scene)
    return _is_airborne(scene, _player_data(scene))
end

function M.make_transfer_callback(scene, chunk_name)
    return function()
        local g = scene.g
        local slot = scene.collect_transfer_slot
        if slot and slot.done and slot.callback and slot.reset then
            local ok_get, finished = pcall(g.invoke, slot.done, "GetValue", _int_arg, 0)
            if ok_get and finished == true then
                local ok_reset = pcall(g.invoke, slot.reset, "Invoke", none)
                local ok_chk, after = pcall(g.invoke, slot.done, "GetValue", _int_arg, 0)
                if ok_reset and ok_chk and after == false then
                    return slot.callback, slot.check
                end
            end
        end
        local callback, values = _run_game_lua(scene, _transfer_callback_lua,
            chunk_name or "@KogyokuCapture/grind-transfer-completion")
        local done = g.invoke(values, "GetValue", _int_arg, 1)
        local ok_rst, reset = pcall(g.invoke, values, "GetValue", _int_arg, 2)
        local check = function() return g.invoke(done, "GetValue", _int_arg, 0) == true end
        if callback and done and ok_rst and reset then
            scene.collect_transfer_slot = {
                callback = callback,
                done = done,
                reset = reset,
                check = check,
            }
        end
        return callback, check
    end
end

local _orig_recover_ground = M.recover_ground
function M.recover_ground(scene, origin, search)
    if world.map_id(scene) ~= scene.map_id then return nil, "map_changed" end
    search = type(search) == "table" and search or {}
    if not search.transfer_callback then
        search.transfer_callback = M.make_transfer_callback(scene, "@KogyokuCapture/air-recover-transfer")
    end
    return _orig_recover_ground(scene, origin, search)
end

local _orig_has_terrain_column = M.has_terrain_column
function M.has_terrain_column(scene, target)
    local ok, loaded = pcall(_orig_has_terrain_column, scene, target)
    if ok then return loaded end
    return nil
end

return M