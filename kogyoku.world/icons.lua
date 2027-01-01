local M = {create_per_frame = 8}
local str, typ = {"System.String"}, {"System.Type"}
local boolean, vector2 = {"System.Boolean"}, {"UnityEngine.Vector2"}
local vector3, parent_args = {"UnityEngine.Vector3"}, {"UnityEngine.Transform", "System.Boolean"}
local color_arg = {"UnityEngine.Color"}
local single2 = {"System.Single", "System.Single"}
local single3 = {"System.Single", "System.Single", "System.Single"}
local single4 = {"System.Single", "System.Single", "System.Single", "System.Single"}
local sprite_args = {"System.String", "System.Boolean", "Azur.Gameplay.UI.ELImageLoadType", "System.Action"}
local pool_limit = 32
local chest_sprite = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_box.png"
local egg_sprite = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_qiboegg.png"
local mythical_sprite = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_1001.png"
local sprites = {
    chest = chest_sprite,
    mimic = chest_sprite,
    egg = egg_sprite,
    egg_nest = egg_sprite,
    star = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_oculus.png",
    special_kibo = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_specialqibo.png",
    puzzle = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_playable_02.png",
    challenge = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_playable_01.png",
    portal = "Assets/Arts/UI/Icon/Interact/tex_dungeon_btn_dianji.png",
    repair = "Assets/Arts/UI/Icon/MapNode/tex_icon_build_hud_repair.png",
    wumi = "Assets/Arts/UI/Icon/MapNode/tex_icon_mapnode_wumi.png",
    photo = "Assets/Arts/UI/Icon/PhotoIcon/tex_photo_icon_sight.png"
}
local chest_colors = {
    wooden = {0xC5, 0x80, 0x49},
    iron = {0x87, 0x96, 0xAD},
    silver = {0xDF, 0xE5, 0xEC},
    gold = {0xFF, 0xD3, 0x4E},
    holy = {0x5B, 0xE0, 0xF2},
    dark = {0xE8, 0x56, 0x64},
    purple = {0xC4, 0x7A, 0xF8},
    mimic = {0xFF, 0x75, 0xB9}
}
local white = {255, 255, 255}
local nest_color = {0xCA, 0xA8, 0xFF}
local portal_border, portal_fill = {0x19, 0x23, 0x36}, {0xFF, 0xDC, 0x75}

local function get_color(ui, rgb)
    ui.colors = ui.colors or {}
    local color = ui.colors[rgb]
    if not color then
        local g = ui.g
        ui.color_class = ui.color_class or g.find("UnityEngine", "Color")
        color = g.new(ui.color_class, single4, rgb[1] / 255, rgb[2] / 255, rgb[3] / 255, 1)
        ui.colors[rgb] = color
    end
    return color
end

local function add_layer(ui, parent, name, component, inset)
    local g = ui.g
    local node = g.new(ui.game_object, str, name)
    local image = g.invoke(node, "AddComponent", typ, component)
    local rect = g.invoke(image, "get_rectTransform", {})
    g.invoke(rect, "SetParent", parent_args, parent, false)
    g.invoke(rect, "set_anchorMin", vector2, g.new(ui.v2, single2, inset, inset))
    g.invoke(rect, "set_anchorMax", vector2, g.new(ui.v2, single2, 1 - inset, 1 - inset))
    local zero = g.new(ui.v2, single2, 0, 0)
    g.invoke(rect, "set_sizeDelta", vector2, zero)
    g.invoke(rect, "set_anchoredPosition", vector2, zero)
    g.invoke(image, "set_raycastTarget", boolean, false)
    return image, rect
end

local function create_portal_icon(ui, node)
    local g = ui.g
    ui.portal_rect_type = ui.portal_rect_type or g.reflection_type(g.find("UnityEngine", "RectTransform"))
    ui.portal_image_type = ui.portal_image_type or g.reflection_type(g.find("UnityEngine.UI", "Image"))
    ui.portal_rotation = ui.portal_rotation or g.new(g.find("UnityEngine", "Vector3"), single3, 0, 0, 45)
    local rect = g.invoke(node, "AddComponent", typ, ui.portal_rect_type)
    -- The native interaction glyph is dark blue. Give it the light backing it has in the interaction prompt.
    local border, border_rect = add_layer(ui, rect, "Portal.Border", ui.portal_image_type, 0.15)
    g.invoke(border_rect, "set_localEulerAngles", vector3, ui.portal_rotation)
    g.invoke(border, "set_color", color_arg, get_color(ui, portal_border))
    local fill = add_layer(ui, border_rect, "Portal.Fill", ui.portal_image_type, 0.07)
    g.invoke(fill, "set_color", color_arg, get_color(ui, portal_fill))
    local glyph = add_layer(ui, rect, "Portal.Glyph", ui.image, 0.20)
    return glyph, rect
end

function M.create(ui, parent, name, kind, size)
    local g = ui.g
    local node = g.new(ui.game_object, str, name)
    local image, rect
    if kind == "portal" then
        image, rect = create_portal_icon(ui, node)
    else
        image = g.invoke(node, "AddComponent", typ, ui.image)
        rect = g.invoke(image, "get_rectTransform", {})
        g.invoke(image, "set_raycastTarget", boolean, false)
    end
    g.invoke(rect, "SetParent", parent_args, parent, false)
    g.invoke(rect, "set_sizeDelta", vector2, size)
    g.invoke(image, "set_preserveAspect", boolean, true)
    return {node = node, rect = rect, image = image, kind = kind, rgb = white}
end

function M.update(ui, entry, target)
    local sprite = target.mythical and mythical_sprite or sprites[target.kind]
    if entry.sprite ~= sprite then
        ui.g.invoke(entry.image, "LoadSprite", sprite_args, sprite, false, 0, nil)
        entry.sprite = sprite
    end
    local rgb = chest_colors[target.chest_type] or (target.kind == "egg_nest" and nest_color or white)
    if entry.rgb == rgb then return end
    ui.g.invoke(entry.image, "set_color", color_arg, get_color(ui, rgb))
    entry.rgb = rgb
end

function M.recycle(ui, entry)
    local pool = ui.pool[entry.kind] or {}
    if #pool >= pool_limit then
        ui.g.invoke(ui.object, "Destroy", {"UnityEngine.Object"}, entry.node)
        return
    end
    ui.g.invoke(entry.node, "SetActive", boolean, false)
    pool[#pool + 1] = entry
    ui.pool[entry.kind] = pool
end

function M.reuse(ui, id, kind)
    local pool = ui.pool[kind]
    local entry = pool and table.remove(pool)
    if entry then ui.g.invoke(entry.node, "set_name", str, "Collectible." .. id) end
    return entry
end

function M.activate(ui, entry)
    ui.g.invoke(entry.node, "SetActive", boolean, true)
end

return M
