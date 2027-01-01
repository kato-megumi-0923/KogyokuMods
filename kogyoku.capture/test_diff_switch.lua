-- test_diff_switch.lua / 离线单测：验证一键刷怪「抓特殊奇波前切至最高难度 + 战斗中回城脱战 + 抓完切回原难度」状态机与内嵌 Lua 模板

local function make_env()
    local env = {
        cur_diff = 1,
        max_diff = 5,
        in_battle = false,
        map_id = 100,
        diff_supported = true,
        req_error_once = nil,
        req_always_fail = false,
        req_history = {},
        transfer_history = {},
        logs = {},
        caught_ids = {},
        group_status = "ready",
        group_info = nil,
        catch_card_ready = false,
        catch_hit_accepted = false,
        catch_succeeded = false,
        pet_count = 10,
    }
    return env
end

local function load_auto_kibo_with_mocks(env)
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
        ready = function() return true end,
        swimming = function() return false end,
        airborne = function() return false end,
        dismiss_pet_reward = function() return false end,
        clear_catch_card = function() end,
        catch_allowed = function() return true end,
        pet_box_full = function() return false end,
        pet_count = function() return env.pet_count end,
        best_catch_card = function()
            return { id = 1000009, num = 10, ball_type = 9, name = "无瑕星结卡" }
        end,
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
            if env.caught_ids[id] then
                return "completed", { catch_members = {}, kill_members = {} }
            end
            local entry = scene.kibo_targets and scene.kibo_targets[id]
            if not entry then
                return "completed", { catch_members = {}, kill_members = {} }
            end
            if entry.has_catch then
                return "ready", {
                    catch_members = {
                        {
                            slot = 0,
                            entity_id = id * 10,
                            name = entry.name or "测试星闪",
                            special_type = entry.special_type or 1,
                            is_boss = false,
                            x = entry.x, y = entry.y, z = entry.z,
                            data = { id = id },
                            handle = { id = id },
                        }
                    },
                    kill_members = {},
                    unloaded_members = {},
                }
            end
            return "ready", {
                catch_members = {},
                kill_members = {
                    {
                        slot = 0,
                        entity_id = id * 10,
                        name = entry.name or "普通奇波",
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
        check_catch_reject = function() return 0 end,
        find_loaded_kibos_in_range = function() return {} end,
        combat_batch = function(_scene, _cur, list, fn)
            for _, m in ipairs(list) do fn(m, 1, nil) end
        end,
        burst_kill = function(_scene, m)
            env.caught_ids[m.wmid or (m.entity_id / 10)] = true
            return "killed"
        end,
        request_catch_card = function()
            env.catch_card_ready = true
            return true
        end,
        poll_catch_card = function()
            if env.catch_card_ready then return "ready", 777 end
            return "pending"
        end,
        hit_catch_monster = function(_scene, handle)
            env.catch_hit_accepted = true
            env.catch_succeeded = true
            env.pet_count = env.pet_count + 1
            if handle and handle.id then
                env.caught_ids[handle.id] = true
            end
            env.caught_at_diff = env.caught_at_diff or {}
            env.caught_at_diff[handle.id] = env.cur_diff
            return "accepted"
        end,
        catch_state = function()
            if env.catch_succeeded then return "succeeded", false end
            return "idle", false
        end,
        is_catching = function() return false end,
        in_battle = function() return env.in_battle, env.in_battle and "IsInFieldBattle" or nil end,
        get_world_difficulty_info = function(_scene, _map_id)
            if not env.diff_supported then return nil end
            return { cur = env.cur_diff, max = env.max_diff }
        end,
        request_world_difficulty = function(_scene, map_id, target_lv)
            env.req_history[#env.req_history + 1] = {
                map_id = map_id,
                target = target_lv,
                at_map = env.map_id,
                in_battle = env.in_battle,
            }
            env.pending_diff = { map_id = map_id, target = target_lv }
            return true
        end,
        poll_world_difficulty = function(_scene, _map_id, target_lv)
            if env.req_always_fail then
                return "error", 9999
            end
            if env.req_error_once then
                local code = env.req_error_once
                env.req_error_once = nil
                return "error", code
            end
            env.cur_diff = target_lv
            return "done", target_lv
        end,
        clear_world_difficulty = function()
            env.pending_diff = nil
        end,
        pick_safe_transit_map = function(_scene, origin)
            if origin == 200 then return nil end
            return 200
        end,
        transfer_map = function(scene, city_id)
            env.transfer_history[#env.transfer_history + 1] = city_id
            env.map_id = city_id
            scene.map_id = city_id
            if city_id == 200 then
                env.in_battle = false
            end
            return true
        end,
    }
    package.loaded["kibo_actions"] = mock_actions
    return require("auto_kibo")
end

local function make_scene(env, targets_map)
    return {
        map_id = env.map_id,
        mode = "world",
        g = {
            get = function(obj, field) return obj[field] end,
        },
        _player_pos = { x = 0, y = 0, z = 0 },
        kibo_targets = targets_map or {},
        kibo_scan_generation = 0,
    }
end

local function make_ctx(env)
    return {
        world_ready = function() return true end,
        log = function(msg) env.logs[#env.logs + 1] = msg end,
    }
end

local function run_ticks(auto_kibo, state, ctx, scene, n, dt)
    for _ = 1, n do
        if not state.running then break end
        auto_kibo.tick(state, ctx, scene, dt or 0.5, true)
    end
end

-- 0. 静态验证 kibo_actions.lua 中所有新增内嵌 Lua 模板都能正确 string.format 且通过 Lua 语法编译
do
    local f = assert(io.open("kibo_actions.lua", "r"))
    local src = f:read("*a")
    f:close()
    local function extract(name)
        local body = src:match("local " .. name .. "%s*=%s*%[=%[(.-)%]=%]")
        assert(body, "missing template " .. name)
        return body
    end
    local function check_compile(label, code)
        local fn, err = load(code, "=" .. label)
        assert(fn ~= nil, label .. " failed to compile: " .. tostring(err))
    end
    local transit_helper = extract("transit_helper_lua")
    check_compile("diff_info_lua", extract("diff_info_lua"):format(100))
    check_compile("diff_req_lua", extract("diff_req_lua"):format("__key", 100, 5))
    check_compile("diff_poll_lua", extract("diff_poll_lua"):format("__key", 100, 5))
    local pick_tail = src:match("local pick_transit_lua%s*=%s*transit_helper_lua%s*%.%.%s*%[=%[(.-)%]=%]")
    assert(pick_tail, "missing pick_transit_lua")
    check_compile("pick_transit_lua", (transit_helper .. pick_tail):format(100))
    local tr_tail = src:match("local transfer_map_lua%s*=%s*transit_helper_lua%s*%.%.%s*%[=%[(.-)%]=%]")
    assert(tr_tail, "missing transfer_map_lua")
    check_compile("transfer_map_lua", (transit_helper .. tr_tail):format(200))
end

-- 1. 非战斗场景：原地升至最高难度 Lv.5 -> 捕捉 -> 自动切回原难度 Lv.1（全程零切图）
do
    local env = make_env()
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [1001] = { id = 1001, name = "闪耀燃喵", has_catch = true, has_kill = false, special_type = 1, x = 10, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 30, 0.5)

    assert(state.running == true, "should remain running")
    assert(state.caught == 1, "should catch the special kibo, got " .. tostring(state.caught))
    assert(env.caught_at_diff[1001] == 5, "should catch at max diff 5, got " .. tostring(env.caught_at_diff[1001]))
    assert(env.cur_diff == 1, "should restore back to origin diff 1, got " .. tostring(env.cur_diff))
    assert(#env.transfer_history == 0, "out-of-combat switch should not transfer map, got " .. #env.transfer_history)
    assert(#env.req_history == 2 and env.req_history[1].target == 5 and env.req_history[2].target == 1,
        "should request boost(5) then restore(1)")
end

-- 2. 战斗中发现星闪：自动传回夏露露村(200)脱战 -> 切 Lv.5 -> 传回新芽山谷(100)不误停 -> 捕捉 -> 切回 Lv.1
do
    local env = make_env()
    env.in_battle = true
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [2001] = { id = 2001, name = "星彩乐乐蛙", has_catch = true, has_kill = false, special_type = 4, x = 20, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 45, 0.5)

    assert(state.running == true, "transit to 200 and back to 100 must NOT stop auto_kibo")
    assert(state.map_id == 100 and scene.map_id == 100, "should return to origin map 100")
    assert(state.caught == 1, "should catch special kibo after transit")
    assert(env.caught_at_diff[2001] == 5, "should catch at max diff 5")
    assert(env.cur_diff == 1, "should restore to origin diff 1")
    assert(#env.transfer_history == 2 and env.transfer_history[1] == 200 and env.transfer_history[2] == 100,
        "should transfer 100 -> 200 -> 100")
    assert(env.req_history[1].at_map == 200 and env.req_history[1].in_battle == false,
        "difficulty switch must run after de-aggro in safe city 200")
end

-- 3. 原地切难度被服务端拒单 -> 自动兜底传回主城脱战重试成功 -> 捕捉
do
    local env = make_env()
    env.in_battle = false
    env.req_error_once = 14099
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [3001] = { id = 3001, name = "异色迅狼", has_catch = true, has_kill = false, special_type = 1, x = 15, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 50, 0.5)

    assert(state.running == true, "fallback transit retry should keep running")
    assert(state.caught == 1 and env.caught_at_diff[3001] == 5, "should succeed at Lv.5 via fallback transit")
    assert(#env.transfer_history == 2 and env.transfer_history[1] == 200 and env.transfer_history[2] == 100,
        "fallback should transfer 200 then back to 100")
    assert(env.cur_diff == 1, "should restore to Lv.1 after catch")
end

-- 4. 连续两只星闪：保持高难度连抓两只，只切高 1 次、全部抓完后只切回 1 次
do
    local env = make_env()
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [4001] = { id = 4001, name = "星闪甲", has_catch = true, has_kill = false, special_type = 1, x = 5, y = 0, z = 0 },
        [4002] = { id = 4002, name = "星闪乙", has_catch = true, has_kill = false, special_type = 4, x = 12, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 50, 0.5)

    assert(state.caught == 2, "should catch both specials, got " .. tostring(state.caught))
    assert(env.caught_at_diff[4001] == 5 and env.caught_at_diff[4002] == 5, "both should be caught at Lv.5")
    assert(env.cur_diff == 1, "should restore to Lv.1 once all specials caught")
    assert(#env.req_history == 2, "should only switch twice total (1->5, 5->1), got " .. #env.req_history)
end

-- 5. 切难度彻底失败（含在主城也失败）：必须先传回原地图再优雅降级按当前难度捕捉，绝不滞留主城
do
    local env = make_env()
    env.in_battle = true
    env.req_always_fail = true
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [5001] = { id = 5001, name = "兜底星闪", has_catch = true, has_kill = false, special_type = 1, x = 8, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 50, 0.5)

    assert(state.running == true, "failed boost must not crash or stop")
    assert(scene.map_id == 100, "must return to origin map 100 even if switch failed in city 200")
    assert(state.caught == 1 and env.caught_at_diff[5001] == 1, "should gracefully catch at origin Lv.1")
end

-- 6. 开关关闭 / 已在最高难度 / 无档位地图：零切难度请求
for _, case in ipairs({
    { name = "disabled", opt = false, cur = 1, max = 5, supported = true },
    { name = "already_max", opt = true, cur = 5, max = 5, supported = true },
    { name = "unsupported_map", opt = true, cur = 1, max = 1, supported = false },
}) do
    local env = make_env()
    env.cur_diff, env.max_diff, env.diff_supported = case.cur, case.max, case.supported
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {
        [6001] = { id = 6001, name = "直抓星闪", has_catch = true, has_kill = false, special_type = 1, x = 5, y = 0, z = 0 },
    })
    local ctx = make_ctx(env)
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = case.opt, kill_boss = false }, scene)
    run_ticks(auto_kibo, state, ctx, scene, 20, 0.5)
    assert(state.caught == 1, case.name .. " should still catch")
    assert(#env.req_history == 0, case.name .. " should make zero difficulty requests")
end

-- 7. 高难度状态下手动停止：脱战时自动原地切回原难度；战斗中不强行回城仅提示
do
    local env = make_env()
    local auto_kibo = load_auto_kibo_with_mocks(env)
    local scene = make_scene(env, {})
    local state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    state.diff_origin = 2
    state.diff_boosted = true
    env.cur_diff = 5
    env.in_battle = false
    auto_kibo.stop(state, "已手动停止", scene)
    assert(#env.req_history == 1 and env.req_history[1].target == 2, "stop out-of-combat should restore diff 2")
    assert(state.message:find("已切回原难度 Lv.2", 1, true) ~= nil, "stop message should note restore")

    env = make_env()
    auto_kibo = load_auto_kibo_with_mocks(env)
    scene = make_scene(env, {})
    state = {}
    auto_kibo.start(state, { max_diff_on_special = true, kill_boss = false }, scene)
    state.diff_origin = 2
    state.diff_boosted = true
    env.cur_diff = 5
    env.in_battle = true
    auto_kibo.stop(state, "已手动停止", scene)
    assert(#env.req_history == 0 and #env.transfer_history == 0, "stop in-combat must not force transfer or switch")
    assert(state.message:find("战斗中未切回原难度 Lv.2", 1, true) ~= nil, "stop message should warn about combat")
end

print("test_diff_switch.lua: ALL 7 SCENARIOS PASSED")
