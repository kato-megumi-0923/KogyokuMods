-- test_party_revive.lua / 离线单测：验证一键刷怪「任意角色阵亡 -> 回主城(200)复活 -> 确认全队存活后返回原地图继续刷怪」与防死循环兜底

local function make_env()
    return {
        map_id = 100,
        ready = true,
        ready_reason = nil,
        party = { known = true, total = 3, dead = 0, alive = 3 },
        revive_map = 200,
        auto_heal_on_city = true,
        transfer_history = {},
        logs = {},
        killed = {},
    }
end

local function load_auto_kibo(env)
    package.loaded["auto_kibo"] = nil
    package.loaded["kibo_actions"] = nil
    package.loaded["kibo_session"] = nil
    package.loaded["grind_move"] = nil
    package.loaded["grind_world"] = nil

    package.loaded["kibo_session"] = {
        begin = function() end,
        finish = function() end,
        waiting = function() end,
        set_mute = function() end,
        poll = function() end,
        recover = function() end,
        unload = function() end,
        after_hotkey = function() end,
    }

    package.loaded["grind_move"] = {
        direct_move_range = 500,
        should_teleport = function() return false end,
    }

    package.loaded["grind_world"] = {
        player = function(scene)
            return scene._player_pos or { x = 0, y = 0, z = 0 }
        end,
        note_special_caught = function() end,
    }

    local mock_actions = {
        boss_wait_timeout = 10,
        kill_range = 50,
        catch_reject_none = 0,
        catch_reject_hp_above = 4,
        catch_reject_mythical_limit = 6,
        ready = function() return env.ready, env.ready_reason end,
        swimming = function() return false end,
        airborne = function() return false end,
        dismiss_pet_reward = function() return false end,
        clear_catch_card = function() end,
        catch_allowed = function() return true end,
        pet_box_full = function() return false end,
        pet_count = function() return 10 end,
        best_catch_card = function() return nil end,
        begin_scan = function(scene)
            scene.kibo_scan = { pending = true }
            return true
        end,
        scan_step = function(scene)
            scene.kibo_scan = nil
            scene.kibo_scan_generation = (scene.kibo_scan_generation or 0) + 1
            return scene.kibo_targets or {}
        end,
        refresh_bosses = function() end,
        move_to = function(scene, target)
            scene._player_pos = { x = target.x, y = target.y, z = target.z }
            return { position = target }
        end,
        inspect_group = function(scene, id)
            local entry = scene.kibo_targets and scene.kibo_targets[id]
            if not entry or env.killed[id] then
                return "completed", { catch_members = {}, kill_members = {} }
            end
            return "ready", {
                catch_members = {},
                kill_members = {
                    {
                        slot = 0,
                        entity_id = id * 10,
                        name = "测试奇波",
                        special_type = 0,
                        is_boss = false,
                        x = entry.x, y = entry.y, z = entry.z,
                        data = { id = id },
                        handle = { id = id },
                    }
                },
                unloaded_members = {},
            }
        end,
        combat_batch = function(scene, cur, list, fn)
            for _, m in ipairs(list) do
                fn(m, 4, nil)
            end
        end,
        burst_kill = function(scene, m)
            if env.party.alive <= 0 then return "no_hero" end
            env.killed[m.data.id] = true
            return "killed"
        end,
        death_confirmed = function() return true end,
        nearby_hostiles = function() return {} end,
        party_health = function()
            return {
                known = env.party.known,
                total = env.party.total,
                dead = env.party.dead,
                alive = env.party.alive,
            }
        end,
        pick_revive_map = function(_, origin)
            return env.revive_map
        end,
        transfer_map = function(scene, target_map_id)
            env.transfer_history[#env.transfer_history + 1] = target_map_id
            env.map_id = target_map_id
            scene.map_id = target_map_id
            if target_map_id == env.revive_map and env.auto_heal_on_city then
                env.party = { known = true, total = 3, dead = 0, alive = 3 }
                env.ready = true
                env.ready_reason = nil
            end
            return true
        end,
        transfer_in_progress = function() return false end,
    }

    package.loaded["kibo_actions"] = mock_actions
    return require("auto_kibo")
end

-- 用例 1：单人阵亡 -> 立即回主城(200)复活 -> 确认全队存活 -> 返回原地图(100)继续刷怪
do
    local env = make_env()
    local auto_kibo = load_auto_kibo(env)
    local scene = {
        map_id = 100,
        kibo_targets = {
            [1001] = { id = 1001, x = 10, y = 0, z = 10, has_kill = true, has_catch = false, is_boss = false },
        },
    }
    local ctx = {
        world_ready = function() return true end,
        log = function(msg) env.logs[#env.logs + 1] = msg end,
    }
    local state = {}
    auto_kibo.start(state, { keep_flash = true, kill_boss = true }, scene)

    -- 模拟队伍中 1 名角色阵亡（仍剩 2 名存活）
    env.party = { known = true, total = 3, dead = 1, alive = 2 }
    auto_kibo.tick(state, ctx, scene, 0.5, true)
    assert(state.running == true, "单人阵亡触发回城复活时不应停止刷怪")
    assert(state.party_revive ~= nil, "应进入 party_revive 状态")
    assert(env.transfer_history[1] == 200, "应优先前往主城 200 复活")
    assert(scene.map_id == 200, "应已切至主城 200")

    -- 推进主城停留与返回原地图
    for _ = 1, 10 do
        auto_kibo.tick(state, ctx, scene, 0.5, true)
    end
    assert(state.running == true, "复活返回原地图后应继续运行")
    assert(state.party_revive == nil, "返回原地图稳定后应清除 party_revive")
    assert(env.transfer_history[2] == 100, "复活完成后应返回原地图 100")
    assert(scene.map_id == 100, "应已返回原地图 100")
end

-- 用例 2：防死循环兜底——回主城后超时仍未复活则安全停止
do
    local env = make_env()
    env.auto_heal_on_city = false
    local auto_kibo = load_auto_kibo(env)
    local scene = { map_id = 100, kibo_targets = {} }
    local ctx = {
        world_ready = function() return true end,
        log = function(msg) env.logs[#env.logs + 1] = msg end,
    }
    local state = {}
    auto_kibo.start(state, { keep_flash = true, kill_boss = true }, scene)

    env.party = { known = true, total = 3, dead = 3, alive = 0 }
    env.ready = false
    env.ready_reason = "等待角色复活"

    -- 即使 actions.ready 返回“等待角色复活”，仍应立即触发回主城
    auto_kibo.tick(state, ctx, scene, 0.5, true)
    assert(env.transfer_history[1] == 200, "全队阵亡等待复活状态也应触发回主城 200")

    -- 持续未复活超过 12s 应安全停止，不反复横跳
    for _ = 1, 30 do
        if not state.running then break end
        auto_kibo.tick(state, ctx, scene, 0.5, true)
    end
    assert(state.running == false, "在主城等待复活超时仍未复活时应自动停止")
    assert(#env.transfer_history == 1, "超时停止后绝不应再次往返传送")
end

print("test_party_revive.lua: all assertions passed")
