-- 回归单测：覆盖从 world.collectibles 1.5.1 合入的核心刷怪优化
-- 1) 指定系列 + 元素混合兜底模式（hybrid）
-- 2) 等模型流式加载期间原地顺手清邻近普通怪（sweep_loading_neighbors）
-- 3) 位移后实际落点偏差自动纠偏 1 次（retry_arrival）
-- 4) 双图确认期间与等待期间，远端缓存均不得直接触发传送

local function reset_env(mock_actions, mock_world)
    package.loaded["auto_kibo"] = nil
    package.loaded["kibo_actions"] = mock_actions
    package.loaded["kibo_session"] = {
        begin = function() end,
        finish = function() end,
        waiting = function() end,
    }
    package.loaded["grind_move"] = {
        direct_move_range = 500,
        should_teleport = function(d2, swimming, force)
            return swimming == true or force == true or (d2 and d2 > 500 * 500)
        end,
    }
    package.loaded["grind_targets"] = {
        kibo_special_label = function() return "异色" end,
    }
    package.loaded["grind_world"] = mock_world
    return require("auto_kibo")
end

local function base_world(pos_ref)
    return {
        map_id = function(sc) return sc.map_id end,
        player = function() return pos_ref end,
    }
end

local function base_ctx()
    local logs = {}
    return {
        world_ready = function() return true end,
        log = function(msg) logs[#logs + 1] = msg end,
        logs = logs,
    }
end

local function base_scene(map_id)
    return {
        map_id = map_id or 100,
        g = {
            get = function(obj, field) return obj and obj[field] end,
        },
        kibo_scan_generation = 0,
        kibo_targets = {},
        kibo_specials = {},
    }
end

-- =========================================================================
-- 场景 1：混合兜底（hybrid）：主系列空 -> 切元素兜底 -> 4s 后切回主系列
-- =========================================================================
do
    local pos = { x = 0, y = 0, z = 0 }
    local seen_scans = {}
    local series_respawned = false
    local killed_ids = {}

    local mock_actions = {
        boss_wait_timeout = 12,
        kill_range = 50,
        dismiss_pet_reward = function() return false end,
        ready = function() return true end,
        swimming = function() return false end,
        in_air = function() return false end,
        clear_catch_card = function() end,
        begin_scan = function(sc) sc.kibo_scan = { active = true } end,
        scan_step = function(sc, opts)
            seen_scans[#seen_scans + 1] = opts.pet_ids ~= nil and "series" or "element"
            sc.kibo_scan = nil
            sc.kibo_scan_generation = (sc.kibo_scan_generation or 0) + 1
            if opts.pet_ids then
                if series_respawned then
                    sc.kibo_targets = {
                        [7001] = { id = 7001, kind = "kibo", x = 5, y = 0, z = 0, has_kill = true },
                    }
                else
                    sc.kibo_targets = {}
                end
            else
                sc.kibo_targets = {
                    [8001] = { id = 8001, kind = "kibo", x = 5, y = 0, z = 0, has_kill = true },
                }
            end
            return sc.kibo_targets
        end,
        refresh_series = function() end,
        refresh_bosses = function() end,
        inspect_group = function(sc, wmid)
            if killed_ids[wmid] then return "completed", {} end
            return "ready", {
                server_confirmed = true,
                catch_members = {},
                kill_members = {
                    { entity_id = wmid * 10, wmid = wmid, slot = 0, is_kibo = true, special_type = 0, x = 5, y = 0, z = 0, name = "怪" },
                },
                unloaded_members = {},
            }
        end,
        combat_batch = function(sc, cur, list, fn)
            for _, m in ipairs(list) do fn(m, 1, nil) end
        end,
        burst_kill = function(sc, m)
            killed_ids[m.wmid] = true
            return "killed"
        end,
        death_confirmed = function() return true end,
        find_loaded_kibos_in_range = function() return {} end,
        find_loaded_nearby_group = function() return nil end,
    }

    local ak = reset_env(mock_actions, base_world(pos))
    local state, ctx, scene = {}, base_ctx(), base_scene(100)
    ak.start(state, {
        pet_ids = { [500043] = true },
        elements = { [1] = true },
        any_elem = true,
        hybrid = true,
        kill_boss = false,
        keep_flash = true,
    }, scene)

    -- Tick 1: 触发首次主系列扫描 begin_scan
    ak.tick(state, ctx, scene, 0.1, true)
    -- Tick 2: 主系列扫描完成且为空 -> 自动切入元素兜底模式并发起元素扫描
    ak.tick(state, ctx, scene, 0.1, true)
    assert(state.hybrid_fallback == true,
        string.format("主系列为空应自动进入元素兜底模式 (scans=%d gen=%d await=%d fb=%s el=%s msg=%s)",
            #seen_scans, scene.kibo_scan_generation or -1, state.await_scan or -1,
            tostring(state.hybrid_fallback), tostring(state.element_options ~= nil), tostring(state.message)))
    assert(seen_scans[1] == "series", "首次扫描应为主系列")

    -- Tick 3: 元素扫描完成并击杀元素怪 8001
    ak.tick(state, ctx, scene, 0.1, true)
    assert(seen_scans[2] == "element", "第二次扫描应为元素兜底")
    assert(killed_ids[8001] == true, "元素兜底期间应击杀元素怪 8001")
    assert(state.message:find("等待指定刷新，元素模式", 1, true) ~= nil, "状态栏应展示元素兜底前缀")

    -- 推进 4.2 秒并模拟主系列刷新 -> 自动切回主扫描并优先击杀 7001
    series_respawned = true
    ak.tick(state, ctx, scene, 4.2, true)
    assert(not state.hybrid_fallback, "到达核对周期后应切回主系列扫描")
    ak.tick(state, ctx, scene, 0.1, true)
    assert(killed_ids[7001] == true, "主系列刷新后应优先击杀主系列怪 7001")
end

-- =========================================================================
-- 场景 2：等待模型加载期间原地顺手清 50m 内普通邻居（不打 Boss / 特殊）
-- =========================================================================
do
    local pos = { x = 0, y = 0, z = 0 }
    local attacked = {}

    local mock_actions = {
        boss_wait_timeout = 12,
        kill_range = 50,
        dismiss_pet_reward = function() return false end,
        ready = function() return true end,
        swimming = function() return false end,
        in_air = function() return false end,
        clear_catch_card = function() end,
        begin_scan = function() end,
        scan_step = function() return {} end,
        refresh_bosses = function() end,
        inspect_group = function()
            return "loading", { server_confirmed = true, any_loading = true, load_stage = 3, loading_slots = { [0] = true } }
        end,
        find_loaded_kibos_in_range = function()
            return {
                { entity_id = 9101, wmid = 9002, slot = 0, is_kibo = true, is_boss = false, is_mythical = false, special_type = 0, name = "普通邻居" },
                { entity_id = 9102, wmid = 9003, slot = 0, is_kibo = true, is_boss = true, is_mythical = false, special_type = 0, name = "Boss邻居" },
                { entity_id = 9103, wmid = 9004, slot = 0, is_kibo = true, is_boss = false, is_mythical = false, special_type = 2, name = "特殊邻居" },
            }
        end,
        combat_batch = function(sc, cur, list, fn)
            for _, m in ipairs(list) do fn(m, 1, nil) end
        end,
        burst_kill = function(sc, m)
            attacked[m.entity_id] = true
            return "killed"
        end,
        death_confirmed = function() return true end,
    }

    local ak = reset_env(mock_actions, base_world(pos))
    local state, ctx, scene = {}, base_ctx(), base_scene(100)
    scene.kibo_scan_generation = 1
    scene.kibo_targets = {
        [9001] = { id = 9001, kind = "kibo", x = 5, y = 0, z = 0, has_kill = true },
        [9002] = { id = 9002, kind = "kibo", x = 15, y = 0, z = 0, has_kill = true },
    }
    ak.start(state, { elements = { [1] = true }, any_elem = true, kill_boss = true, keep_flash = true }, scene)
    state.current = {
        id = 9001,
        target = scene.kibo_targets[9001],
        phase = "wait_load",
        standoff = 7,
        elapsed = 0,
        load_started = 0,
        load_window = 4,
        placement = { position = { x = 0, y = 0, z = 0 } },
        travel_origin = { x = 100, y = 0, z = 0 },
        arrival_check = nil,
        killed_slots = {},
        skip_slots = {},
        damaged_slots = {},
        approached_slots = {},
    }

    ak.tick(state, ctx, scene, 0.1, true)
    assert(attacked[9101] == true, "等待加载期间应原地顺手击杀 50m 内普通邻居")
    assert(attacked[9102] == nil, "等待加载顺手清怪绝不能攻击 Boss")
    assert(attacked[9103] == nil, "等待加载顺手清怪绝不能攻击特殊奇波")
    assert(state.current and state.current.id == 9001, "顺手清邻居不得切换当前正在等待的主目标")
end

-- =========================================================================
-- 场景 3：位移后真实落点偏差自动纠偏（严格最多 1 次）
-- =========================================================================
do
    local pos = { x = 0, y = 0, z = 0 }
    local move_calls = {}

    local mock_actions = {
        boss_wait_timeout = 12,
        kill_range = 50,
        dismiss_pet_reward = function() return false end,
        ready = function() return true end,
        swimming = function() return false end,
        in_air = function() return false end,
        clear_catch_card = function() end,
        begin_scan = function() end,
        scan_step = function() return {} end,
        refresh_bosses = function() end,
        inspect_group = function()
            return "loading", { server_confirmed = true, any_loading = true, load_stage = 3, loading_slots = { [0] = true } }
        end,
        move_to = function(sc, target, standoff, use_tp, search)
            move_calls[#move_calls + 1] = {
                avoid = search and search.avoid_position,
                avoid_radius = search and search.avoid_radius,
                closer_than = search and search.closer_than,
            }
            -- 模拟第二次位移依然被地形滑偏到距目标 25m
            pos.x = 75
            return { position = { x = 93, y = 0, z = 0 } }
        end,
        find_loaded_kibos_in_range = function() return {} end,
        find_loaded_nearby_group = function() return nil end,
    }

    local ak = reset_env(mock_actions, base_world(pos))
    local state, ctx, scene = {}, base_ctx(), base_scene(100)
    scene.kibo_scan_generation = 1
    local tgt = { id = 9501, kind = "kibo", x = 100, y = 0, z = 0, has_kill = true }
    scene.kibo_targets = { [9501] = tgt }
    ak.start(state, { elements = { [1] = true }, any_elem = true, kill_boss = false, keep_flash = true }, scene)
    -- 模拟首次位移已落地，但玩家实际被拉回到了 x=70（离目标 30m，离计划落点 93 有 23m）
    pos.x = 70
    state.current = {
        id = 9501,
        target = tgt,
        phase = "wait_load",
        standoff = 7,
        elapsed = 0,
        load_started = 0,
        load_window = 4,
        placement = { position = { x = 93, y = 0, z = 0 } },
        travel_origin = { x = 0, y = 0, z = 0 },
        arrival_check = true,
        killed_slots = {},
        skip_slots = {},
        damaged_slots = {},
        approached_slots = {},
    }

    -- 超过 arrival_grace(0.5s) -> 触发一次纠偏回到 travel
    ak.tick(state, ctx, scene, 0.6, true)
    assert(state.current.phase == "travel", "落点偏差超限时应切回 travel 纠偏一次")
    assert(state.current.arrival_corrected == true, "应标记 arrival_corrected 防止重复纠偏")

    -- 执行纠偏移动 -> 再次落回 wait_load，且不会触发第二次纠偏
    ak.tick(state, ctx, scene, 0.1, true)
    assert(#move_calls == 1, "应恰好执行 1 次纠偏移动")
    assert(move_calls[1].avoid and move_calls[1].avoid.x == 93, "纠偏移动应避开旧计划落点")
    assert(move_calls[1].avoid_radius == 0.5, "纠偏移动避让半径应为 0.5m")
    assert(state.current.phase == "wait_load", "纠偏移动完成后应进入 wait_load")

    -- 再过 1 秒即使仍偏离，也不能再触发第二次纠偏
    ak.tick(state, ctx, scene, 1.0, true)
    assert(#move_calls == 1, "同一波内绝不能触发第二次纠偏")
end

-- =========================================================================
-- 场景 4：首次无目标后需复扫，连续两次跨图无收获才进入等待
-- =========================================================================
do
    local pos = { x = 0, y = 0, z = 0 }
    local transferred_to = nil
    local remote_ready = false

    local mock_actions = {
        boss_wait_timeout = 12,
        kill_range = 50,
        dismiss_pet_reward = function() return false end,
        ready = function() return true end,
        swimming = function() return false end,
        in_air = function() return false end,
        clear_catch_card = function() end,
        begin_scan = function(sc) sc.kibo_scan = { active = true } end,
        scan_step = function(sc)
            sc.kibo_scan = nil
            sc.kibo_scan_generation = (sc.kibo_scan_generation or 0) + 1
            sc.kibo_targets = {}
            return {}
        end,
        refresh_series = function() end,
        refresh_bosses = function() end,
        has_remote_series_ready = function(sc, target_map)
            return target_map == 101 and remote_ready
        end,
        find_loaded_kibos_in_range = function() return {} end,
        find_loaded_nearby_group = function() return nil end,
    }

    local ak = reset_env(mock_actions, base_world(pos))
    local state, ctx, scene = {}, base_ctx(), base_scene(100)
    ak.start(state, {
        pet_ids = { [500043] = true },
        elements = {},
        any_elem = false,
        kill_boss = false,
        keep_flash = true,
        dual_map = true,
        transfer_world = function(to)
            transferred_to = to
            return "ok"
        end,
    }, scene)
    scene.kibo_scan_generation = 1
    state.await_scan = 0
    ak.tick(state, ctx, scene, 0.1, true)
    remote_ready = true
    ak.tick(state, ctx, scene, 0.1, true)
    assert(not transferred_to, "不能根据远端缓存跳过本图复扫")
    -- 本图 100 复扫确认空 -> 切往 101 -> 101 复扫确认空 -> 双图均已确认空，直接进入等待，不再多切回 100
    ak.tick(state, ctx, scene, 5, true)
    assert(not transferred_to and scene.kibo_scan, "应先重新扫描本图")
    ak.tick(state, ctx, scene, 0.1, true)
    assert(transferred_to == 101, "应切往另一张图确认")
    scene.map_id, transferred_to = 101, nil
    ak.tick(state, ctx, scene, 0.1, true)
    ak.tick(state, ctx, scene, 0.1, true)
    ak.tick(state, ctx, scene, 5, true)
    assert(not transferred_to and scene.kibo_scan, "到达另一张图应先复扫确认")
    ak.tick(state, ctx, scene, 0.1, true)
    assert(not transferred_to and state.waiting_respawn and state.grind_round.until_at, "双图各确认空一次后应直接等待，不再多切回首图")
    for _ = 1, 100 do ak.tick(state, ctx, scene, 1, true) end
    assert(not transferred_to and not state.dual_switch, "等待期间远端缓存不得触发跨图")
end

print("ALL test_v151_merge PASS")
