local targets = require("targets")
local icons = require("icons")
local egg_filter = require("egg_filter")
local M = {}
local none, str, typ = {}, {"System.String"}, {"System.Type"}
local single2, single3 = {"System.Single", "System.Single"}, {"System.Single", "System.Single", "System.Single"}
local vector2, vector3 = {"UnityEngine.Vector2"}, {"UnityEngine.Vector3"}
local boolean = {"System.Boolean"}
local parent_args = {"UnityEngine.Transform", "System.Boolean"}
local color_arg = {"UnityEngine.Color"}
local matrix, rect = {"UnityEngine.Matrix4x4"}, {"UnityEngine.Rect"}
local direction_radius = 42

function M.new(g)
    local function component(ns, name) return g.reflection_type(assert(g.find(ns, name))) end
    return {
        g = g, labels = {}, pool = {}, game_object = g.find("UnityEngine", "GameObject"),
        object = g.find("UnityEngine", "Object"), utility = g.find("Lens.Framework.Utility", "LuaUtility"),
        v2 = g.find("UnityEngine", "Vector2"), v3 = g.find("UnityEngine", "Vector3"),
        screen = g.find("UnityEngine", "Screen"),
        canvas = component("UnityEngine", "Canvas"), canvas_group = component("UnityEngine", "CanvasGroup"),
        image = component("Lens.Framework.UI", "LImage"), text = component("TMPro", "TextMeshProUGUI")
    }
end

local function destroy(h, obj)
    h.g.invoke(h.object, "Destroy", {"UnityEngine.Object"}, obj)
end

function M.clear(h)
    if h.root then destroy(h, h.root); h.root = nil end
    if h.handle then
        h.g.invoke(h.utility, "DestroyObject", {"Lens.Framework.Utility.LuaUtility.AsyncOperationHandleGameObject"}, h.handle)
        h.handle = nil
    end
    h.parent, h.group, h.alpha, h.labels = nil, nil, nil, {}
    h.pending, h.layout, h.scale, h.pool = nil, nil, nil, {}
end

local function ensure_canvas(h)
    if h.root then return end
    local g = h.g
    h.handle = assert(g.invoke(h.utility, "LoadGameObjectSync", str, "UI/Pages/Main/challengePointItem.prefab"))
    local template = g.invoke(g.get(h.handle, "gameObject"), "get_transform", none)
    h.size = g.invoke(template, "get_sizeDelta", none)
    local distance = assert(g.invoke(template, "Find", str, "distance"))
    h.distance_template = g.invoke(distance, "get_gameObject", none)
    h.origin = g.new(h.v2, single2, 0, 0)
    h.center = g.new(h.v2, single2, 0.5, 0.5)
    h.root = g.new(h.game_object, str, "AzurLua.WorldCollectibles")
    g.invoke(h.object, "DontDestroyOnLoad", {"UnityEngine.Object"}, h.root)
    h.overlay = g.invoke(h.root, "AddComponent", typ, h.canvas)
    h.group = g.invoke(h.root, "AddComponent", typ, h.canvas_group)
    g.invoke(h.group, "set_blocksRaycasts", boolean, false)
    g.invoke(h.group, "set_alpha", {"System.Single"}, h.alpha or 0)
    g.invoke(h.overlay, "set_renderMode", {"UnityEngine.RenderMode"}, 0)
    g.invoke(h.overlay, "set_sortingOrder", {"System.Int32"}, 1000)
    h.parent = g.invoke(h.root, "get_transform", none)
end

function M.set_alpha(h, alpha)
    if h and h.alpha ~= alpha then
        if h.group then h.g.invoke(h.group, "set_alpha", {"System.Single"}, alpha) end
        h.alpha = alpha
    end
end

local function anchor_to_origin(h, rect)
    h.g.invoke(rect, "set_anchorMin", vector2, h.origin)
    h.g.invoke(rect, "set_anchorMax", vector2, h.origin)
end

local function new_distance(h, parent)
    local g = h.g
    local distance = g.invoke(h.object, "Instantiate", {"UnityEngine.Object", "UnityEngine.Transform", "System.Boolean"},
                              h.distance_template, parent, false)
    return g.invoke(distance, "GetComponent", typ, h.text)
end

local function new_label(h, id, kind)
    local entry = icons.create(h, h.parent, "Collectible." .. id, kind, h.size)
    anchor_to_origin(h, entry.rect)
    entry.text = new_distance(h, entry.rect)
    return entry
end

local function update_distance(h, entry, distance)
    if distance ~= entry.distance then
        h.g.invoke(entry.text, "set_text", str, tostring(distance))
        entry.distance = distance
    end
end

local function new_direction(h, parent)
    local g = h.g
    h.direction_rect_type = h.direction_rect_type or g.reflection_type(g.find("UnityEngine", "RectTransform"))
    h.direction_image_type = h.direction_image_type or g.reflection_type(g.find("UnityEngine.UI", "Image"))
    h.direction_bar_size = h.direction_bar_size or g.new(h.v2, single2, 10, 2.5)
    h.direction_color = h.direction_color or g.new(g.find("UnityEngine", "Color"),
        {"System.Single", "System.Single", "System.Single", "System.Single"}, 0.35, 0.90, 0.60, 1)
    local node = g.new(h.game_object, str, "Direction")
    local rect = g.invoke(node, "AddComponent", typ, h.direction_rect_type)
    g.invoke(rect, "SetParent", parent_args, parent, false)
    g.invoke(rect, "set_anchorMin", vector2, h.center)
    g.invoke(rect, "set_anchorMax", vector2, h.center)
    g.invoke(rect, "set_sizeDelta", vector2, h.origin)
    for _, tilt in ipairs({-math.pi / 4, math.pi / 4}) do
        local bar = g.new(h.game_object, str, "Direction.Bar")
        local image = g.invoke(bar, "AddComponent", typ, h.direction_image_type)
        local bar_rect = g.invoke(image, "get_rectTransform", none)
        g.invoke(bar_rect, "SetParent", parent_args, rect, false)
        anchor_to_origin(h, bar_rect)
        g.invoke(bar_rect, "set_sizeDelta", vector2, h.direction_bar_size)
        g.invoke(bar_rect, "set_anchoredPosition", vector2, g.new(h.v2, single2, -4 * math.cos(tilt), -4 * math.sin(tilt)))
        g.invoke(bar_rect, "set_localEulerAngles", vector3, g.new(h.v3, single3, 0, 0, math.deg(tilt)))
        g.invoke(image, "set_raycastTarget", boolean, false)
        g.invoke(image, "set_color", color_arg, h.direction_color)
    end
    return {node = node, rect = rect}
end

local function update_direction(h, entry, angle)
    local g, direction = h.g, entry.direction
    if angle == nil then
        if direction and direction.angle ~= nil then
            g.invoke(direction.node, "SetActive", boolean, false)
            direction.angle = nil
        end
    else
        direction = direction or new_direction(h, entry.rect)
        entry.direction = direction
        if angle ~= direction.angle then
            local offset = g.new(h.v2, single2, direction_radius * math.cos(angle), direction_radius * math.sin(angle))
            g.invoke(direction.rect, "set_anchoredPosition", vector2, offset)
            g.invoke(direction.rect, "set_localEulerAngles", vector3, g.new(h.v3, single3, 0, 0, math.deg(angle)))
            if direction.angle == nil then g.invoke(direction.node, "SetActive", boolean, true) end
            direction.angle = angle
        end
    end
end

local function place_label(h, row, entry)
    update_direction(h, entry, row.direction)
    local x, y = row.x, row.y
    if x ~= entry.x or y ~= entry.y then
        h.g.invoke(entry.rect, "set_anchoredPosition", vector2, h.g.new(h.v2, single2, x, y))
        entry.x, entry.y = x, y
    end
end

local function show(h, row, entry)
    icons.update(h, entry, row)
    update_distance(h, entry, row.distance)
    place_label(h, row, entry)
end

function M.flush(h)
    if not h or not h.alpha or h.alpha <= 0 or not h.pending then return end
    ensure_canvas(h)
    if h.scale ~= h.layout.scale then
        h.g.invoke(h.overlay, "set_scaleFactor", {"System.Single"}, h.layout.scale)
        h.scale = h.layout.scale
    end
    local limit = math.min(h.next_label + icons.create_per_frame - 1, #h.pending)
    for i = h.next_label, limit do
        local row = h.pending[i]
        local entry = icons.reuse(h, row.id, row.kind)
        local reused = entry ~= nil
        entry = entry or new_label(h, row.id, row.kind)
        show(h, row, entry)
        if reused then icons.activate(h, entry) end
        h.labels[row.id] = entry
    end
    h.next_label = limit + 1
    if limit == #h.pending then h.pending = nil end
end

local function camera_changed(h, camera)
    if h.projection_cache_unavailable then return true end
    local g = h.g
    local view = g.invoke(camera, "get_worldToCameraMatrix", none)
    local projection = g.invoke(camera, "get_projectionMatrix", none)
    local viewport = g.invoke(camera, "get_pixelRect", none)
    local changed = not h.view or not g.invoke(view, "Equals", matrix, h.view)
        or not g.invoke(projection, "Equals", matrix, h.projection)
        or not g.invoke(viewport, "Equals", rect, h.viewport)
    h.view, h.projection, h.viewport = view, projection, viewport
    return changed
end

local function projection_changed(h, camera)
    local ok, changed = pcall(camera_changed, h, camera)
    if not ok then h.projection_cache_unavailable = true end
    return not ok or changed
end

local function project(h, row, camera, width, height, scale)
    local g = h.g
    local screen = g.invoke(camera, "WorldToScreenPoint", vector3, row.pos)
    local x, y, depth = g.get(screen, "x") / scale, g.get(screen, "y") / scale, g.get(screen, "z")
    row.x, row.y, row.direction = targets.place(x, y, depth, width, height)
end

function M.follow(h, camera)
    local layout = h.layout
    if not layout or #layout.rows == 0 or not h.alpha or h.alpha <= 0 or not camera then return end
    if not projection_changed(h, camera) then return end
    layout.moved = true
    for _, row in ipairs(layout.rows) do
        project(h, row, camera, layout.w, layout.height, layout.scale)
        local entry = h.labels[row.id]
        if entry then place_label(h, row, entry) end
    end
end

local function units_disposed(g, watched)
    for _, unit in ipairs(watched) do
        if g.invoke(unit, "IsDispose", none) then return true end
    end
    return false
end

local function nearer(a, b)
    if a.squared_distance == b.squared_distance then return a.id < b.id end
    return a.squared_distance < b.squared_distance
end

local function nearby_labels(rows)
    table.sort(rows, nearer)
    local selected, counts = {}, targets.counts()
    for _, row in ipairs(rows) do
        if row.kind == "special_kibo" or counts[row.kind] < 5 then
            selected[#selected + 1] = row
            counts[row.kind] = counts[row.kind] + 1
        end
    end
    return selected
end

function M.draw(h, units, camera, player, radius, enabled, guide, nearby, marker_egg_filter)
    local g = h.g
    local w, height = g.invoke(h.screen, "get_width", none), g.invoke(h.screen, "get_height", none)
    -- Kibo can start with the guide already hidden. Keep the last UI scale
    -- or use screen pixels until a visible guide supplies its canvas again.
    local scale = h.scale or 1
    if guide then
        if not h.canvas_source or h.guide ~= guide then
            local canvas = g.invoke(guide.go, "GetComponentInParent", typ, h.canvas)
            h.canvas_source = g.invoke(canvas, "get_rootCanvas", none)
            h.guide = guide
        end
        scale = g.invoke(h.canvas_source, "get_scaleFactor", none)
    end
    w, height = w / scale, height / scale
    local px, py, pz = g.get(player, "x"), g.get(player, "y"), g.get(player, "z")
    local mask = targets.enabled_mask(enabled)
    local egg_sig = marker_egg_filter and marker_egg_filter.sig or ""
    local changed = projection_changed(h, camera)
    local layout = h.layout
    if not changed and layout and not layout.moved and layout.units == units and layout.radius == radius and layout.mask == mask
        and layout.egg_sig == egg_sig and layout.nearby == nearby
        and layout.px == px and layout.py == py and layout.pz == pz and layout.guide == guide
        and layout.w == w and layout.height == height and layout.scale == scale and not units_disposed(g, layout.watched) then
        return layout.counts
    end
    local rows, watched = {}, {}
    for id, target in pairs(units) do
        local distance, squared_distance = targets.visible_distance(g, target, enabled, px, py, pz, radius)
        if distance and (target.kind ~= "egg" or not marker_egg_filter or egg_filter.matches_marker_egg(marker_egg_filter, target, id)) then
            rows[#rows + 1] = {id = id, kind = target.kind, chest_type = target.chest_type, mythical = target.mythical,
                               distance = distance, squared_distance = squared_distance, pos = target.pos}
            if target.unit then watched[#watched + 1] = target.unit end
        end
    end
    if nearby then rows = nearby_labels(rows) end
    local shown, counts = {}, targets.counts()
    for _, row in ipairs(rows) do
        project(h, row, camera, w, height, scale)
        shown[row.id] = row.kind
        counts[row.kind] = counts[row.kind] + 1
    end
    for id, entry in pairs(h.labels) do
        if shown[id] ~= entry.kind then icons.recycle(h, entry); h.labels[id] = nil end
    end
    if h.overlay and h.scale ~= scale then
        g.invoke(h.overlay, "set_scaleFactor", {"System.Single"}, scale)
        h.scale = scale
    end
    local pending = {}
    for _, row in ipairs(rows) do
        local entry = h.labels[row.id]
        if entry then show(h, row, entry) else pending[#pending + 1] = row end
    end
    h.layout = {units = units, radius = radius, mask = mask, egg_sig = egg_sig, px = px, py = py, pz = pz, guide = guide,
                w = w, height = height, scale = scale, watched = watched, nearby = nearby,
                counts = counts, rows = rows}
    h.pending, h.next_label = #pending > 0 and pending or nil, 1
    return counts
end

return M
