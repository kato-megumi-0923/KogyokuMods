local icons = require("icons")
local targets = require("targets")
local egg_filter = require("egg_filter")
local M = {}
local none, str = {}, {"System.String"}
local single2 = {"System.Single", "System.Single"}
local vector2, vector3 = {"UnityEngine.Vector2"}, {"UnityEngine.Vector3"}
local matrix = {"UnityEngine.Matrix4x4"}
local object_arg = {"UnityEngine.Object"}
local boolean = {"System.Boolean"}
local parent_args = {"UnityEngine.Transform", "System.Boolean"}

function M.new(g)
    return {
        g = g, markers = {}, pool = {},
        game_object = g.find("UnityEngine", "GameObject"),
        object = g.find("UnityEngine", "Object"),
        v2 = g.find("UnityEngine", "Vector2"),
        image = g.reflection_type(assert(g.find("Lens.Framework.UI", "LImage")))
    }
end

function M.clear(map)
    if map and map.root then
        map.g.invoke(map.object, "Destroy", object_arg, map.root)
        map.root, map.parent, map.layer, map.area, map.markers, map.scale = nil, nil, nil, nil, {}, nil
        map.pool = {}
    end
    if map then map.page, map.pending, map.data, map.layer, map.projection = nil, nil, nil, nil, nil end
end

function M.hide(map)
    if not map then return end
    if map.layer and map.root then
        local g = map.g
        if g.invoke(map.object, "op_Implicit", object_arg, map.root) then
            g.invoke(map.root, "SetActive", boolean, false)
            g.invoke(map.parent, "SetParent", parent_args, nil, false)
        else
            M.clear(map)
        end
    end
    map.page, map.pending, map.data, map.layer = nil, nil, nil, nil
end

local function get_page(g)
    -- The native bridge cannot disambiguate GetPage(string) from GetPage<T>(string).
    local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
    local player = g.invoke(manager, "get_PlayerManager", none)
    local env = g.get(player, "luaEnv")
    local values = g.invoke(env, "DoString", {"System.String", "System.String", "XLua.LuaTable"},
                            'return C_UIMgr.GetPage("pageBigMap")', "@Collectibles/map", nil)
    return g.invoke(values, "GetValue", {"System.Int32"}, 0)
end

local function attach(map)
    local g = map.g
    if not map.root then
        map.root = g.new(map.game_object, str, "AzurLua.CollectiblesMap")
        map.parent = g.invoke(map.root, "get_transform", none)
    end
    g.invoke(map.parent, "SetParent", parent_args, map.layer, false)
    g.invoke(map.parent, "SetAsFirstSibling", none)
    g.invoke(map.root, "SetActive", boolean, true)
end

local function place(map, entry, target)
    icons.update(map, entry, target)
    local g = map.g
    if entry.scale ~= map.scale then
        g.invoke(entry.rect, "set_sizeDelta", vector2, map.size)
        entry.scale = map.scale
    end
    if entry.revision ~= map.revision or entry.x ~= target.x or entry.y ~= target.y or entry.z ~= target.z then
        local pos = g.invoke(map.data, "WorldToLocal", vector3, target.pos)
        g.invoke(entry.rect, "set_anchoredPosition", vector2,
                 g.new(map.v2, single2, g.get(pos, "x"), g.get(pos, "y")))
        entry.revision, entry.x, entry.y, entry.z = map.revision, target.x, target.y, target.z
    end
end

function M.flush(map)
    if not map or not map.pending then return end
    if not map.root then attach(map) end
    local limit = math.min(map.next_marker + icons.create_per_frame - 1, #map.pending)
    for i = map.next_marker, limit do
        local row = map.pending[i]
        local entry = icons.reuse(map, row.id, row.target.kind)
        local reused = entry ~= nil
        if not entry then
            entry = icons.create(map, map.parent, "Collectible." .. row.id, row.target.kind, map.size)
            entry.scale = map.scale
        end
        place(map, entry, row.target)
        if reused then icons.activate(map, entry) end
        map.markers[row.id] = entry
    end
    map.next_marker = limit + 1
    if limit == #map.pending then map.pending = nil end
end

function M.draw(map, scene, player, radius, enabled, marker_egg_filter)
    local counts = targets.counts()
    local g = map.g
    map.page = map.page or get_page(g)
    local data = map.page and g.get(map.page, "mapData")
    if not data or g.get(data, "sceneId") ~= scene.map_id or not player then
        M.hide(map)
        return counts
    end
    local layer = g.get(map.page, "m_entityNode")
    local scale = g.invoke(data, "get_imgScale", none)
    if not layer or scale <= 0 then M.hide(map); return counts end
    local area = g.invoke(data, "get_areaId", none)
    if map.root and not g.invoke(map.object, "op_Implicit", object_arg, map.root) then
        local page = map.page
        M.clear(map)
        map.page = page
    end
    if map.scale ~= scale then map.size = g.new(map.v2, single2, 60 / scale, 60 / scale) end
    local layer_id = g.invoke(layer, "GetInstanceID", none)
    local reattach = map.layer_id ~= layer_id or not map.layer
    local projection = g.get(data, "w2LMatrix")
    if not map.projection or map.area ~= area or not g.invoke(projection, "Equals", matrix, map.projection) then
        map.revision = (map.revision or 0) + 1
    end
    map.projection = projection
    map.layer, map.layer_id, map.data, map.area, map.scale = layer, layer_id, data, area, scale
    local px, py, pz = g.get(player, "x"), g.get(player, "y"), g.get(player, "z")
    local shown, pending = {}, {}
    for id, target in pairs(scene.units) do
        if targets.visible_distance(g, target, enabled, px, py, pz, radius)
            and (target.kind ~= "egg" or not marker_egg_filter or egg_filter.matches_marker_egg(marker_egg_filter, target, id)) then
            local entry = map.markers[id]
            if entry and entry.kind ~= target.kind then
                icons.recycle(map, entry)
                entry = nil
                map.markers[id] = nil
            end
            if entry then place(map, entry, target) else pending[#pending + 1] = {id = id, target = target} end
            shown[id] = true
            counts[target.kind] = counts[target.kind] + 1
        end
    end
    for id, entry in pairs(map.markers) do
        if not shown[id] then
            icons.recycle(map, entry)
            map.markers[id] = nil
        end
    end
    if map.root and reattach then attach(map) end
    map.pending, map.next_marker = #pending > 0 and pending or nil, 1
    return counts, true
end

return M
