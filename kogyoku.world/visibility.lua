local M = {}
local empty = {}
local str = {"System.String"}
local bool_arg = {"System.Boolean"}
local handle_arg = {"Lens.Gameplay.Modules.BigWorld.EntityHandle"}
local path = "/[UI Root]/pageMainCity/board/module_screenGuide/moduleScreenGuide(Clone)"

local function list_non_empty(g, container)
    if not container then return false, false end
    local ok, count = pcall(g.invoke, container, "get_Count", empty)
    if ok and type(count) == "number" then
        return count > 0, true
    end
    return false, false
end

local function player_in_battle(scene, bm)
    local g = scene.g
    local pm = g.invoke(scene.world, "get_playerMgr", empty)
    local pd = pm and g.invoke(pm, "get_myPlayerData", empty)
    local handle = pd and g.invoke(pd, "GetPlayerMainControl", bool_arg, false)
    if handle then return g.invoke(bm, "IsInBattle", handle_arg, handle) end
end

local function battle_manager_active(scene)
    local g = scene.g
    if scene.battle_manager == nil then
        local ok, cls = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "BattleManager")
        scene.battle_manager = (ok and cls) or false
    end
    local bm = scene.battle_manager
    if not bm then return nil end

    local checked = false
    for _, method in ipairs({"IsInFieldBattle", "IsInBossBattle", "IsInKiBoBattle"}) do
        local ok, active = pcall(g.invoke, bm, method, empty)
        if ok and type(active) == "boolean" then
            checked = true
            if active then return true end
        end
    end

    local ok_ib, in_b = pcall(player_in_battle, scene, bm)
    if ok_ib and type(in_b) == "boolean" then
        checked = true
        if in_b then return true end
    end

    local ok_bnc, bnc = pcall(g.get, bm, "battleNormalCenter")
    if ok_bnc and bnc then
        local ok_cnt, bcnt = pcall(g.get, bnc, "battleCount")
        if ok_cnt and type(bcnt) == "number" then
            checked = true
            if bcnt > 0 then return true end
        end
        for _, method in ipairs({"GetInMyFightMonsterIdList", "GetInBattleMonsterEntityId", "GetNowBattleInfoList"}) do
            local ok_l, list = pcall(g.invoke, bnc, method, empty)
            if ok_l and list then
                local non_empty, valid = list_non_empty(g, list)
                if valid then checked = true end
                if non_empty then return true end
            end
        end
    end

    local ok_rg, rg = pcall(g.get, bm, "relationGraph")
    if ok_rg and rg then
        local ok_el, elist = pcall(g.invoke, rg, "GetMyPlayerEnemyList", empty)
        if ok_el and elist then
            local non_empty, valid = list_non_empty(g, elist)
            if valid then checked = true end
            if non_empty then return true end
        end
    end

    local ok_uib, uib = pcall(g.invoke, scene.world, "get_UIBattleDataMgr", empty)
    if ok_uib and uib then
        local ok_md, mdict = pcall(g.get, uib, "_monsterEntityDict")
        if ok_md and mdict then
            local non_empty = list_non_empty(g, mdict)
            if non_empty then return true end
        end
    end

    if checked then return false end
    return nil
end

function M.mode(scene)
    local g = scene.g
    scene.ui = scene.ui or assert(g.find("Azur.Gameplay.UI", "UIManager"))
    local story = g.invoke(scene.world, "get_StoryMgr", empty)
    if story and g.invoke(story, "get_IsPlaying", empty) then return "story" end
    if g.invoke(scene.ui, "IsPageOpeningOrOpened", str, "pageBigMap") then
        return g.invoke(scene.ui, "IsPageShowed", str, "pageBigMap") and "map" or "hidden"
    end
    if g.invoke(scene.ui, "IsPageShowed", str, "pageMainCity") then return "world" end
    return "hidden"
end

function M.in_battle(scene, manager)
    local g = scene.g
    manager = manager or g.invoke(scene.world, "get_SpecialMonsterHudManager", empty)
    if not manager or g.get(manager, "m_MainScreenTipsInBattle") ~= true then return false end
    -- Instant kills via AliveElementSystem.InjectElement can leave EPlayerFightState/
    -- m_MainScreenTipsInBattle stuck true after combat has already ended; cross-check
    -- BattleManager so world markers and one-click tasks are not hidden indefinitely.
    local active = battle_manager_active(scene)
    if active ~= nil then return active end
    return true
end

function M.alpha(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_SpecialMonsterHudManager", empty)
    if not manager or M.in_battle(scene, manager) then return 0 end
    if not g.invoke(manager, "CanCheckShowHud", empty) then return 0 end
    local gate = scene.guide
    if not gate then
        local go = g.invoke(g.find("UnityEngine", "GameObject"), "Find", str, path)
        if not go then return 0 end
        gate = {go = go, canvases = {}, groups = {}}
        local group = g.reflection_type(g.find("UnityEngine", "CanvasGroup"))
        local canvas = g.reflection_type(g.find("UnityEngine", "Canvas"))
        local tr = g.invoke(go, "get_transform", empty)
        local inherit = true
        while tr do
            local c = g.invoke(tr, "GetComponent", {"System.Type"}, canvas)
            if c then table.insert(gate.canvases, c) end
            local a = inherit and g.invoke(tr, "GetComponent", {"System.Type"}, group)
            if a then
                table.insert(gate.groups, a)
                inherit = not g.invoke(a, "get_ignoreParentGroups", empty)
            end
            tr = g.invoke(tr, "get_parent", empty)
        end
        scene.guide = gate
    end
    if not g.invoke(gate.go, "get_activeInHierarchy", empty) then scene.guide = nil; return 0 end
    for _, canvas in ipairs(gate.canvases) do
        if not g.invoke(canvas, "get_enabled", empty) then return 0 end
    end
    local alpha = 1
    for _, group in ipairs(gate.groups) do
        if g.invoke(group, "get_enabled", empty) then alpha = alpha * g.invoke(group, "get_alpha", empty) end
    end
    return alpha
end

return M
