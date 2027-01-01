-- Only one-click Kibo owns audio. Hotkey attacks share the post-combat checks.
local actions = require("kibo_actions")
local world = require("grind_world")
local M = {}
local empty, boolean = {}, {"System.Boolean"}
local handle = {"Lens.Gameplay.Modules.BigWorld.EntityHandle"}
local big_world = "Lens.Gameplay.Modules.BigWorld"
local system_type = {"System.Type"}
local transmit = {big_world .. ".ETransmitType", big_world .. ".ITransmitArgs"}
local exit_callback = {"System.Action<System.Int32>"}
local volume_args = {"System.String", "System.Single"}
local prefix = "RTPC_System_Volume_"

local function apply(audio, levels)
    local ok, done = pcall(actions.apply_gameplay_volumes, {g = audio.g}, levels)
    if ok and done then return true end
    -- World teardown may already have released the game Lua environment.
    -- Still attempt every channel, including after a partial write.
    local engine = audio.g.find("", "AkSoundEngine")
    if not engine then return false end
    local complete = true
    for i, level in pairs(levels) do
        local sent, result = pcall(audio.g.invoke, engine, "SetRTPCValue", volume_args,
            prefix .. actions.audio_channels[i], level)
        if not sent or result == false or (type(result) == "number" and result ~= 1) then complete = false end
    end
    return complete
end

local function sync_audio(state, scene)
    local audio = state.kibo_audio
    if not state.quiet then
        if not audio then return true end
        if audio.verify_restore then
            -- One delayed check catches a dropped restore without continuously
            -- overriding player changes once the session has ended.
            local ok, current = pcall(actions.gameplay_volumes, {g = audio.g})
            local missing = {}
            if ok and current then
                for i, level in ipairs(current) do
                    if level == 0 and audio.saved[i] > 0 then missing[i] = audio.saved[i] end
                end
            end
            if next(missing) and not apply(audio, missing) then return false end
            state.kibo_audio = nil
            return true
        end
        if not apply(audio, audio.saved) then return false end
        audio.verify_restore = true
        return true
    end
    if not scene or not scene.g then return false end
    local current = actions.gameplay_volumes({g = scene.g})
    if not current then return false end
    if not audio then
        -- Snapshot only once. Never replace the original mix with a muted readback.
        audio = {g = scene.g, saved = current, rewrites = 0}
        state.kibo_audio = audio
    end
    local mute = {}
    for i, level in ipairs(current) do
        -- A rapid restart can race the asynchronous restore.
        if level ~= 0 or (audio.verify_restore and audio.saved[i] > 0) then mute[i] = 0 end
    end
    audio.verify_restore = nil
    if not next(mute) then
        audio.rewrites = 0
        return true
    end
    audio.rewrites = audio.rewrites + 1
    return apply(audio, mute)
end

local function update_audio(state, scene)
    -- Wwise posts volume changes asynchronously. Check again on a later tick
    -- and throughout transfers, even when the setter returned AK_Success.
    state.audio_retry = 0.35
    local ok, done = pcall(sync_audio, state, scene)
    if not ok or not done then return false end
    if not state.kibo_audio then
        state.audio_retry, state.audio_warned = nil, nil
    elseif state.kibo_audio.verify_restore or state.kibo_audio.rewrites > 0 then
        state.audio_retry = 0.1
    end
    return true
end

function M.set_mute(state, scene, enabled)
    if state.options then state.options.mute = enabled end
    if (state.quiet or false) == enabled then return end
    state.quiet = enabled
    update_audio(state, scene)
end

function M.begin(state, scene)
    state.exit_check, state.exit_watch = nil, nil
    M.set_mute(state, scene, not state.options or state.options.mute ~= false)
end

local function new_check(map_id, flags_only)
    return {map_id = map_id, checks = 0, elapsed = 0, next_check = 0.1, flags_only = flags_only}
end

function M.waiting(state)
    state.exit_watch = nil
    state.exit_check = new_check(state.map_id)
end

function M.after_hotkey(state, map_id)
    if state.running and not state.waiting_respawn then return end
    -- An attack invalidates earlier idle samples, including for a one-frame kill.
    -- Preserve any outstanding field request from the one-click worker.
    local check = state.exit_check
    state.exit_watch = nil
    if check and check.map_id == map_id and not check.probe then
        check.checks, check.clean_since, check.next_check = 0, nil, check.elapsed
    else
        state.exit_check = new_check(map_id, true)
    end
end

function M.recover(state, action)
    M.waiting(state)
    -- A later queued command can overwrite the saved action. In that case
    -- only arm the full recovery if a battle flag is actually set on load.
    state.exit_check.probe = action ~= "start" and action ~= "grind_start" and action ~= "stop"
end

function M.finish(state, scene)
    if state.running or state.quiet then M.waiting(state) end
    state.quiet = nil
    update_audio(state, scene)
end

local function player_data(scene)
    local g = scene.g
    local pm = g.invoke(scene.world, "get_playerMgr", empty)
    local pd = pm and g.invoke(pm, "get_myPlayerData", empty)
    local player = pd and g.invoke(pd, "get_playerEntity", empty)
    if not player or g.invoke(player, "IsValid", empty) ~= true then return end
    local entity = g.invoke(player, "get_entity", empty)
    return entity and g.get(entity, "data"), pd, player, entity
end

-- BattleControlSystem can remain in combat independently of both PlayerData
-- and the HUD. Resolve it from the current player, never a cached handle.
local function battle_control(g, entity)
    local systems = entity and g.invoke(entity, "get_m_systemDict", empty)
    local class = systems and g.find(big_world, "BattleControlSystem")
    local key = class and g.reflection_type(class)
    if not key or not g.invoke(systems, "ContainsKey", system_type, key) then return end
    local control = g.invoke(systems, "get_Item", system_type, key)
    return control and g.get(control, "isInBattle"), control
end

local function battle_flag_set(scene, flags_only)
    local g = scene.g
    local hud = g.invoke(scene.world, "get_SpecialMonsterHudManager", empty)
    local tips = hud and g.get(hud, "m_MainScreenTipsInBattle")
    if tips == true then return true end
    local data, _, _, entity = player_data(scene)
    local active = data and g.invoke(data, "get_isInBattleSwtichState", empty)
    if active == true then return true end
    if not flags_only then
        local bm = g.find("Lens.Gameplay.Modules.BigWorld", "BattleManager")
        if bm and g.invoke(bm, "IsInFieldBattle", empty) == true then return true end
    end
    if tips == false and active == false then return battle_control(g, entity) end
end

-- WorldImmediateBattle = 0, NormalBattle = 0, StartState = 2. A persistent
-- normal handle alone is not an encounter. Both owners must name the same
-- running, empty field, with no new group or monster waiting to enter.
local function empty_normal_field(g, bm, center)
    local id = g.get(center, "curNormalFieldEntityId")
    if not id or id <= 0
        or g.get(center, "_currentBattleType") ~= 0
        or g.invoke(center, "get_dependentMonsterEnd", empty) ~= true then return end
    local function vacant(owner, name)
        local list = g.get(owner, name)
        return list and g.invoke(list, "get_Count", empty) == 0
    end
    local function resolve(h)
        if not h or g.invoke(h, "IsValid", empty) ~= true then return end
        local entity = g.invoke(h, "get_entity", empty)
        local data = entity and g.get(entity, "data")
        if data and g.invoke(data, "get_entityId", empty) == id then return data, entity end
    end
    if not resolve(g.get(center, "curNormalFieldEntity")) then return end
    local data, entity = resolve(g.invoke(bm, "get_battleFieldEntity", empty))
    if data and g.invoke(data, "get_battleType", empty) == 0
        and g.invoke(data, "get_battleFieldState", empty) == 2
        and g.invoke(data, "get_enterTimelinePlaying", empty) == false
        and vacant(data, "monsterEntityList") and vacant(data, "staticMonsterEntityDic")
        and vacant(data, "worldMonsterEntityDic") and vacant(entity, "m_monsterCreateCallBackDic") then
        return id
    end
end

-- A leftover fight ID alone cannot establish that its enemy is gone.
-- Check both live registries without a distance or HP cutoff (including BREAK).
-- Defer on incomplete reads or a crowded scene instead of scanning unboundedly.
local function orphaned_ids(g, bm, list, count)
    local int = {"System.Int32"}
    if count < 1 or count > 16 then return end
    local ids, keys = {}, {}
    for i = 0, count - 1 do
        local id = g.invoke(list, "get_Item", int, i)
        if type(id) ~= "number" or id <= 0 then return end
        ids[id], keys[i+1] = true, id
    end
    local wm = g.find("Lens.Gameplay.Modules.BigWorld", "WorldManager")
    local instance = wm and g.invoke(wm, "get_Instance", empty)
    local entities = instance and g.get(instance, "m_entityManager")
    if not entities then return end
    local remaining = 48
    for _, field in ipairs({"m_monsterList", "m_kiBoEntityList"}) do
        local registry = g.get(entities, field)
        local n = registry and g.invoke(registry, "get_Count", empty)
        if not n or n < 0 or n > remaining then return end
        remaining = remaining - n
        for i = 0, n - 1 do
            local item = g.invoke(registry, "get_Item", int, i)
            if not item then return end
            -- Registries may contain handles or the bound entities themselves.
            local ok, valid = pcall(g.invoke, item, "IsValid", empty)
            local h, entity = item, item
            if ok then
                if valid ~= true then return end
                entity = g.invoke(h, "get_entity", empty)
            else
                h = g.invoke(item, "get_BindHandle", empty)
                if not h or g.invoke(h, "IsValid", empty) ~= true then return end
            end
            if g.invoke(bm, "IsInBattle", handle, h) ~= false then return end
            local data = entity and g.get(entity, "data")
            local id = data and g.invoke(data, "get_entityId", empty)
            if not id or id <= 0 or ids[id] then return end
        end
    end
    return table.concat(keys, ",")
end

-- Field battle can outlive the encounter. Never override an actual battle,
-- transition, hostile relation or active encounter record.
local function idle_player(scene, flags_only)
    local g = scene.g
    local bm = g.find("Lens.Gameplay.Modules.BigWorld", "BattleManager")
    if not bm then return nil, "BattleManager" end
    for _, method in ipairs({"IsInBossBattle", "IsInKiBoBattle", "IsBossFight"}) do
        if g.invoke(bm, method, empty) ~= false then return nil, method end
    end
    local field = g.invoke(bm, "IsInFieldBattle", empty)
    if type(field) ~= "boolean" or (field and flags_only) then return nil, "IsInFieldBattle" end
    local center = g.get(bm, "battleNormalCenter")
    if not center or g.get(center, "battleCount") ~= 0
        or g.get(center, "curSpecialFieldEntityId") ~= 0
        or g.invoke(center, "get_inBattleGroupCount", empty) ~= 0
        or g.invoke(center, "get_isInSwtichBattle", empty) ~= false
        or g.invoke(center, "get_isExitingBattle", empty) ~= false then return nil, "战斗组或切换状态" end
    for _, name in ipairs({"_pendingEnterBattleGroups", "_battleQueue"}) do
        local queue = g.get(center, name)
        if not queue or g.invoke(queue, "get_Count", empty) ~= 0 then return nil, name end
    end
    for _, method in ipairs({"GetInBattleMonsterEntityId", "GetNowBattleInfoList"}) do
        local list = g.invoke(center, method, empty)
        if not list or g.invoke(list, "get_Count", empty) ~= 0 then return nil, method end
    end
    local ui = g.invoke(scene.world, "get_UIBattleDataMgr", empty)
    local monsters = ui and g.get(ui, "_monsterEntityDict")
    if not monsters or g.invoke(monsters, "get_Count", empty) ~= 0 then return nil, "界面敌人列表" end
    local graph = g.get(bm, "relationGraph")
    if not graph then return nil, "relationGraph" end
    local enemies = g.invoke(graph, "GetMyPlayerEnemyList", empty)
    if not enemies or g.invoke(enemies, "get_Count", empty) ~= 0 then return nil, "角色敌人列表" end
    local data, pd, player, owner = player_data(scene)
    local main = pd and g.invoke(pd, "GetPlayerMainControl", boolean, false)
    if not main or not data or g.invoke(main, "IsValid", empty) ~= true
        or g.invoke(bm, "IsInBattle", handle, main) ~= false
        or g.invoke(bm, "IsInBattle", handle, player) ~= false
        or g.invoke(graph, "IsInBattle", handle, player) ~= false
        or g.invoke(graph, "IsInBattle", handle, main) ~= false then return nil, "角色交战状态" end
    local entity = g.invoke(main, "get_entity", empty)
    local hero = entity and g.get(entity, "data")
    local hud = g.invoke(scene.world, "get_SpecialMonsterHudManager", empty)
    if not hud or not hero or g.invoke(hero, "get_battleId", empty) ~= 0
        or g.invoke(data, "get_battleId", empty) ~= 0 then return nil, "角色战斗编号或界面未就绪" end
    local list = g.invoke(center, "GetInMyFightMonsterIdList", empty)
    local count = list and g.invoke(list, "get_Count", empty)
    local residue = field and "IsInFieldBattle" or nil
    if count ~= 0 then
        if flags_only then return nil, "GetInMyFightMonsterIdList" end
        local ids = count and orphaned_ids(g, bm, list, count)
        if not ids then return nil, "GetInMyFightMonsterIdList" end
        residue = tostring(field) .. "/" .. ids
    end
    if field then
        local id = empty_normal_field(g, bm, center)
        if not id then return nil, "普通战场仍在运行或切换" end
        return data, hud, residue .. ":" .. id, owner, bm, id
    end
    return data, hud, residue, owner
end

local function can_exit_control(scene, control, player_id)
    local g = scene.g
    local bound = g.get(control, "m_playerEntity")
    if not bound or g.invoke(bound, "IsValid", empty) ~= true then return false end
    local entity = g.invoke(bound, "get_entity", empty)
    local data = entity and g.get(entity, "data")
    if not data or g.invoke(data, "get_entityId", empty) ~= player_id then return false end
    local dungeon = g.invoke(scene.world, "get_DungeonMgr", empty)
    local relation = g.find(big_world, "BattleRelationUtil")
    return dungeon and g.invoke(dungeon, "CheckIsDungeonScene", empty) == false
        and relation and g.invoke(relation, "IsInMyBusinessBattle", empty) == false
end

local function reconcile(check, scene, unloading)
    -- The view caches its map between draws. The world may already have changed.
    if world.map_id(scene) ~= check.map_id then return "地图切换中" end
    local data, hud, residue, owner, field_manager, field_id = idle_player(scene, check.flags_only)
    if not data then return hud end -- reason for deferring
    local g = scene.g
    local player_id = g.invoke(data, "get_entityId", empty)
    if not player_id or player_id <= 0 then return "角色未就绪" end
    local active = g.invoke(data, "get_isInBattleSwtichState", empty)
    local tips = g.get(hud, "m_MainScreenTipsInBattle")
    if type(active) ~= "boolean" or type(tips) ~= "boolean" then return "战斗标记未就绪" end
    local fighting, control = battle_control(g, owner)
    if type(fighting) ~= "boolean" then return "战斗控制器未就绪" end
    if not field_manager and ((fighting and residue) or not can_exit_control(scene, control, player_id)) then
        return "等待战斗关系和副本结束"
    end
    -- A single unload callback is insufficient to diagnose stale field state.
    -- Let the new VM take its own consecutive samples on the current map.
    if check.checks == 0 or check.residue ~= residue or check.player_id ~= player_id
        or (fighting and not check.fighting) then
        check.checks, check.residue_since, check.clean_since = 0, check.elapsed, nil
    end
    check.fighting = fighting
    check.residue, check.player_id = residue, player_id
    check.checks = check.checks + 1
    if residue and (check.checks < 3 or check.elapsed - check.residue_since < 3) then return end
    if not unloading and check.checks < 3 then return end

    if field_manager then
        -- The callback is optional. Let the game tear down the encounter;
        -- only repair presentation after IsInFieldBattle itself turns false.
        if unloading or check.exit_requested == field_id then return check.exit_error or "等待普通战场退出" end
        check.exit_requested = field_id
        local ok, err = pcall(g.invoke, field_manager, "ForceOutBattle", exit_callback, nil)
        if not ok then
            check.exit_error = tostring(err)
            return check.exit_error
        end
        check.changed, check.exit_error = true, nil
        return "等待普通战场退出"
    end
    check.exit_requested, check.exit_error = nil, nil
    if fighting then
        -- Let the player system deliver the normal exit to its listeners.
        -- Do not clear the visible flags while the controller is still locked.
        if unloading then return "等待重载后核实战斗控制器" end
        local event = g.get(g.find(big_world, "ETransmitType"), "FightExit")
        if type(event) ~= "number" then return "退战事件未就绪" end
        check.changed, check.clean_since = true, nil
        g.invoke(owner, "Transmit", transmit, event, nil)
        if battle_control(g, owner) ~= false then return "战斗控制器未退出" end
        check.fighting = false
        active = g.invoke(data, "get_isInBattleSwtichState", empty)
        tips = g.get(hud, "m_MainScreenTipsInBattle")
    end
    if active then
        check.changed, check.clean_since = true, nil
        g.invoke(data, "SetIsInBattleState", boolean, false)
    end
    if tips and g.get(hud, "m_MainScreenTipsInBattle") == true then
        check.changed, check.clean_since = true, nil
        g.invoke(hud, "SetMainScreenTipsBattleActive", boolean, false)
    end
    -- Both setters can return normally without the change sticking.
    if g.invoke(data, "get_isInBattleSwtichState", empty) ~= false then return "角色战斗标记" end
    if g.get(hud, "m_MainScreenTipsInBattle") ~= false then return "主界面战斗标记" end
    if not unloading then
        local idle = actions.battle_music_idle(scene)
        if idle == nil then return "战斗音乐状态未就绪" end
        if not idle then
            -- FightExit can unlock equipment without restoring the world BGM.
            -- Recheck on later ticks before replaying an asynchronous event.
            if residue then return "等待交战记录清空" end
            check.changed, check.clean_since = true, nil
            if not actions.end_battle_music(scene) then return "战斗音乐事件未就绪" end
            return "等待非战斗音乐状态"
        end
    end
    -- The immediate readback is only a baseline. Three subsequent ticks must
    -- independently pass the encounter guards and read both flags as false.
    if not check.clean_since then
        check.clean_since, check.readbacks = check.elapsed, 0
    else
        check.readbacks = check.readbacks + 1
    end
end

local function check_exit(state, ctx, scene, dt, unloading)
    local check = state.exit_check or state.exit_watch
    if not check then return end
    if scene and scene.map_id then
        -- On reload there is no worker map yet. Bind to the first valid map.
        check.map_id = check.map_id or scene.map_id
        if scene.map_id ~= check.map_id then
            state.exit_check, state.exit_watch = nil, nil
            return
        end
    end
    if not scene or not scene.map_id or scene.mode ~= "world" then
        check.checks, check.clean_since = 0, nil
        return
    end
    check.elapsed = check.elapsed + dt
    if not unloading and check.elapsed < check.next_check then return end
    if not ctx.world_ready() then
        check.checks, check.clean_since, check.next_check = 0, nil, check.elapsed + 0.15
        return
    end
    if check.probe or state.exit_watch then
        local ok, active = pcall(battle_flag_set, scene, check.flags_only)
        if not ok or active ~= true then
            if ok and active == false then state.exit_check = nil end
            check.next_check = check.elapsed + 0.5
            return
        end
        state.exit_check, state.exit_watch = check, nil
        check.probe = nil
    end
    local ok, reason = pcall(reconcile, check, scene, unloading)
    if not ok or reason then
        check.checks, check.clean_since = 0, nil
        if (not check.flags_only or not ok or check.changed)
            and check.elapsed >= (check.warn_after or 8) and check.warned ~= reason then
            check.warned, check.warn_after = reason, check.elapsed + 8
            ctx.log("奇波 · 仍在等待退战确认 · " .. tostring(reason))
        end
    elseif check.clean_since and unloading then
        state.exit_check = nil
        -- The next VM must take its own samples. One unload read is not proof.
        return
    elseif check.clean_since and check.readbacks >= 3 and check.elapsed - check.clean_since >= 2 then
        state.exit_check = nil
        -- A delayed notification can reassert just the controller or PlayerData.
        -- Watch flags on this map without owning future fields.
        state.exit_watch = new_check(check.map_id, true)
        if check.changed or not check.flags_only then
            ctx.log(("奇波 · 已确认战斗控制器、角色、主界面和音乐均已退战 · 地图 %d · 角色 %d · 连续回读 %d 次")
                :format(check.map_id, check.player_id, check.readbacks))
        end
        return
    end
    -- Back off during long battles, then sample quickly again once idle.
    check.next_check = check.elapsed + (check.checks == 0 and check.elapsed >= 8 and 1 or 0.15)
end

function M.unload(state, ctx, scene)
    -- No more ticks on this VM. Try once with all combat guards still in place.
    if state.audio_retry then update_audio(state, scene) end
    if state.exit_check and not state.exit_check.flags_only then check_exit(state, ctx, scene, 0, true) end
end

function M.poll(state, ctx, scene, dt, attacking)
    if state.audio_retry then
        state.audio_retry = state.audio_retry - dt
        if state.audio_retry <= 0 then
            local ok = update_audio(state, scene)
            local reset = state.quiet and state.kibo_audio and state.kibo_audio.rewrites >= 3
            if (not ok or reset) and not state.audio_warned then
                state.audio_warned = true
                ctx.log(reset and "一键刷怪 · 多次回读到非零音量，正在重新静音"
                    or "一键刷怪 · 音量调整未完成，稍后重试")
            end
        end
    end
    if attacking then scene = nil end
    check_exit(state, ctx, scene, dt, false)
end

return M
