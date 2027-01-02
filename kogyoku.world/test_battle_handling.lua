-- test_battle_handling.lua / 验证 kogyoku.world 进战处理（默认安全脱战、可选极速清怪、防卡死、全模式接管与末尾复核）
_G.os = nil -- 模拟插件宿主沙盒（无 os 表）

local logs = {}
local player_pos = {x = 0, y = 0, z = 0}
local completed = {}
local burst_calls = 0
local teleport_calls = {}
local escape_battle_calls = {}
local enemies_fn = function() return {}, {}, {} end
local burst_fn = function() return "no_damage" end
local on_move_hook = nil

package.loaded["targets"] = {
    default_range = 5000,
    default_nearby_range = 350,
    kibo_special_label = function(st) return st == 2 and "闪光" or "特殊" end,
}
package.loaded["egg_filter"] = {
    from_settings = function() return {wild_enabled = false, nests_enabled = false} end,
    describe = function() return "奇波蛋" end,
    matches = function() return true end,
}
package.loaded["gather_catalog"] = {
    parse_selection = function() return nil end,
    matches_selection = function() return false end,
}
package.loaded["collect_combat"] = {
    find_in_battle_enemies = function(...)
        return enemies_fn(...)
    end,
    burst_kill = function(...)
        burst_calls = burst_calls + 1
        return burst_fn(...)
    end,
}
package.loaded["collect_placement"] = {
    direct_move_range = 500,
    should_teleport = function(d2) return (d2 or 0) > 500^2 end,
}
package.loaded["world"] = {
    player = function() return player_pos end,
    gather_available = function(_, id) return not completed[id] end,
    gather_retryable = function(_, id) return not completed[id] end,
    gather_breaking = function() return false end,
    note_gather_collected = function() end,
    note_pickup = function(s, id) if s and s.units then s.units[id] = nil end end,
    flush_gather_cooldown = function() end,
    transfer_in_progress = function() return false end,
}
package.loaded["collect_actions"] = {
    ready = function() return true end,
    idle = function() return true end,
    swimming = function() return false end,
    airborne = function() return false end,
    suppress_idle = function()
        return {
            personal_playing = function() return false end,
            release = function() end,
        }
    end,
    visible_gather = function() return nil end,
    gather_here = function(_, id, target, pos)
        if completed[id] then return false end
        local dx = target.x - pos.x
        local dy = target.y - pos.y
        local dz = target.z - pos.z
        return (dx * dx + dy * dy + dz * dz) <= 16
    end,
    move = function(_, target, id, search)
        player_pos = {x = target.x, y = target.y, z = target.z}
        local plan = {anchor = {x = target.x, y = target.y, z = target.z}, position = {x = target.x, y = target.y, z = target.z}}
        if on_move_hook then on_move_hook("move", id, target) end
        if search and search.on_move then search.on_move(plan) end
        return plan
    end,
    teleport = function(_, target, id, search)
        teleport_calls[#teleport_calls + 1] = {id = id, x = target.x, z = target.z}
        player_pos = {x = target.x, y = target.y, z = target.z}
        local plan = {anchor = {x = target.x, y = target.y, z = target.z}, position = {x = target.x, y = target.y, z = target.z}}
        if on_move_hook then on_move_hook("teleport", id, target) end
        if search and search.on_move then search.on_move(plan) end
        return plan
    end,
    escape_battle = function(_, origin, threat, search)
        escape_battle_calls[#escape_battle_calls + 1] = {
            use_teleport = search and search.use_teleport,
            escape_dist = search and search.escape_dist,
            min_sep = search and search.min_sep,
        }
        local dist = (search and search.escape_dist) or 100
        player_pos = {x = origin.x + dist, y = origin.y, z = origin.z}
        local plan = {anchor = {x = player_pos.x, y = player_pos.y, z = player_pos.z}, position = {x = player_pos.x, y = player_pos.y, z = player_pos.z}}
        if on_move_hook then on_move_hook("escape_battle", nil, player_pos) end
        if search and search.on_move then search.on_move(plan) end
        return plan
    end,
    interact = function(_, id, target)
        completed[id] = true
        return (target and target.kind == "gather") and "sent_quick" or "sent"
    end,
    face = function() return false end,
    complete = function(_, id)
        return completed[id] == true
    end,
}

local auto_collect = require("auto_collect")
local battle = require("collect_battle")

local function reset_env()
    logs, completed, teleport_calls, escape_battle_calls = {}, {}, {}, {}
    player_pos = {x = 0, y = 0, z = 0}
    burst_calls = 0
    enemies_fn = function() return {}, {}, {} end
    burst_fn = function() return "no_damage" end
    on_move_hook = nil
end

local function make_ctx(strategy_ref)
    return {
        world_ready = function() return true end,
        log = function(msg) logs[#logs + 1] = msg end,
        setting = function(k, def)
            if k == "battle_strategy" then return strategy_ref.val end
            if k == "gather_speed_mode" then return "turbo" end
            return def
        end,
    }
end

-- 场景 1：默认安全脱战（escape）不打怪、远距传送去 90m+ 点位、被拉进战点位末尾复核 1 次并成功补采
do
    reset_env()
    local strategy = {val = nil} -- 未设置时默认 escape
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = false,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [1] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 2, y = 0, z = 0},
            [2] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 35, y = 0, z = 0}, -- 太近(<90m)
            [3] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 120, y = 0, z = 0}, -- 远距安全点
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {gather = {gather_mining = true}, gather_speed_mode = "turbo"},
        name = "野外采集物",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3

    -- 先让角色选定并到达点位 1，随即模拟野怪拉进战
    enemies_fn = function()
        local m = {entity_id = 9001, name = "幽幽稻草人", x = 3, y = 0, z = 0}
        return {m}, {}, {m}
    end
    on_move_hook = function(kind, id, pos)
        if kind == "teleport" and (pos.x - 3)^2 + pos.z^2 >= 80^2 then
            scene.in_battle = false -- 拉远 90m+ 后脱战
        end
    end

    state.current = {id = 1, target = scene.units[1], elapsed = 0, retry_in = 0}
    scene.in_battle = true
    auto_collect.tick(state, ctx, scene, 0.05, false, "战斗中")

    assert(burst_calls == 0, "默认安全脱战模式下严禁调用 burst_kill，实际调用次数=" .. tostring(burst_calls))
    assert(#teleport_calls == 1 and teleport_calls[1].id == 3,
        "安全脱战应直接传送至 90m+ 外点位 3，实际=" .. tostring(teleport_calls[1] and teleport_calls[1].id))
    assert(state.gather_recheck[1] == true, "首次进战点位 1 应进入末尾复核而非永久作废")

    -- 推进完成剩余点位与末尾复核（复核时不再进战）
    for _ = 1, 200 do
        if not state.running then break end
        auto_collect.tick(state, ctx, scene, 0.1, not scene.in_battle, "")
    end
    assert(not state.running and state.completed, "收集应顺利完成")
    assert(completed[1] and completed[2] and completed[3], "点位 1 经末尾复核后应成功补采，全部 3 点完成")
    assert(state.failed == 0, "不应产生失败计数")
    assert(burst_calls == 0, "全程安全脱战模式零伤害注入")
end

-- 场景 2：末尾复核时再次进战 -> 正式跳过并脱战，绝不死循环，且不误扣其他失败点计数
do
    reset_env()
    local strategy = {val = "escape"}
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = false,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [1] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 20, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {gather = {gather_mining = true}, gather_speed_mode = "turbo"},
        name = "野外采集物",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3
    state.failed = 2 -- 预置 2 个历史失败点，验证复核不会误扣

    enemies_fn = function()
        local m = {entity_id = 9002, name = "幽幽稻草人", x = 20, y = 0, z = 0}
        return {m}, {}, {m}
    end
    on_move_hook = function(kind, id, pos)
        if kind == "escape_battle" then
            scene.in_battle = false
        elseif id == 1 then
            scene.in_battle = true
        end
    end

    local ticks = 0
    for _ = 1, 200 do
        if not state.running then break end
        ticks = ticks + 1
        auto_collect.tick(state, ctx, scene, 0.1, not scene.in_battle, "")
    end
    assert(not state.running and state.completed, "二次进战后应安全结束，不能死循环")
    assert(state.failed == 3, "预置 2 次失败 + 二次进战跳过 1 次应精确等于 3，实际=" .. tostring(state.failed))
    assert(#escape_battle_calls >= 2, "两次进战均应触发远距传送脱战，实际=" .. tostring(#escape_battle_calls))
    assert(escape_battle_calls[1].use_teleport == true and escape_battle_calls[1].escape_dist >= 100,
        "兜底脱战应优先走 100m+ 远距传送")
end

-- 场景 3：可选极速清怪模式（kill）面对 probing/no_damage 交替的打不动怪 -> <=3.5s 硬超时拉黑并转脱战（绝不卡 24s）
do
    reset_env()
    local strategy = {val = "kill"}
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = true,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [1] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 2, y = 0, z = 0},
            [2] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 140, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {gather = {gather_mining = true}, gather_speed_mode = "turbo"},
        name = "野外采集物",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3
    state.current = {id = 1, target = scene.units[1], elapsed = 0, retry_in = 0}

    local scarecrow = {entity_id = 7777, name = "幽幽稻草人", x = 3, y = 0, z = 0}
    enemies_fn = function() return {scarecrow}, {}, {scarecrow} end
    local flip = 0
    burst_fn = function()
        flip = flip + 1
        return (flip % 2 == 0) and "probing" or "no_damage"
    end

    local elapsed = 0
    while elapsed < 6.0 and not state.battle_escape do
        auto_collect.tick(state, ctx, scene, 0.1, false, "战斗中")
        elapsed = elapsed + 0.1
    end
    assert(state.battle_escape ~= nil, "probing/no_damage 交替应在硬超时内切入脱战，实际耗时=" .. tostring(elapsed))
    assert(elapsed <= 3.8, "单怪硬超时不应超过 3.8s（彻底告别 24s），实际=" .. tostring(elapsed))
    assert(state.battle_unattackable[7777] ~= nil, "超时怪 7777 必须进入跨逃跑保留黑名单")

    -- 模拟一次脱战重入，验证 60s 内不会回头再打 7777
    local calls_before = burst_calls
    battle.release_escape(state)
    auto_collect.tick(state, ctx, scene, 0.1, false, "战斗中")
    assert(burst_calls == calls_before, "黑名单中的 7777 在 60s 内不得再次调用 burst_kill")
    assert(state.battle_escape ~= nil, "所有在场怪均在黑名单时应立即再次脱战")
end

-- 场景 4：极速清怪模式下进战但扫不到任何仇恨怪 -> 1.5s 后自动远距脱战（防永久卡死）
do
    reset_env()
    local strategy = {val = "kill"}
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = true,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {},
    }
    local state = {}
    auto_collect.start(state, {
        options = {gather = {gather_mining = true}, gather_speed_mode = "turbo"},
        name = "野外采集物",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3
    enemies_fn = function() return {}, {}, {} end

    local elapsed = 0
    while elapsed < 3.0 and not state.battle_escape do
        auto_collect.tick(state, ctx, scene, 0.1, false, "战斗中")
        elapsed = elapsed + 0.1
    end
    assert(state.battle_escape ~= nil, "扫不到仇恨怪应在 1.5s 左右触发自动脱战而非永久卡死")
    assert(elapsed <= 2.0, "无怪进战兜底脱战耗时过长：" .. tostring(elapsed))
    assert(#escape_battle_calls >= 1, "应调用远距 escape_battle 脱战")
end

-- 场景 5：极速清怪模式遇到特殊奇波 -> 绝不攻击 + 永久避让区不因末尾复核而释放
do
    reset_env()
    local strategy = {val = "kill"}
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = true,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [1] = {kind = "gather", category = "gather_mining", spawner_id = 10573, x = 2, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {gather = {gather_mining = true}, gather_speed_mode = "turbo"},
        name = "野外采集物",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3
    state.current = {id = 1, target = scene.units[1], elapsed = 0, retry_in = 0}

    local sp = {entity_id = 8888, name = "岩甲蜥", special_type = 2, x = 3, y = 0, z = 0}
    enemies_fn = function() return {sp}, {sp}, {} end

    auto_collect.tick(state, ctx, scene, 0.1, false, "战斗中")
    assert(burst_calls == 0, "特殊奇波严禁调用 burst_kill")
    assert(state.attempted[1] == true and not state.gather_recheck[1], "特殊奇波附近点位应永久跳过")
    assert(battle.in_avoid_zone(state, {x = 5, z = 0}) == true, "应建立永久特殊奇波避让区")
    assert(battle.release_temp_avoid_zones(state) == false, "永久避让区不得被末尾复核释放")
    assert(battle.in_avoid_zone(state, {x = 5, z = 0}) == true, "永久避让区应依然有效")
end

-- 场景 6：全模式接管（开箱模式进战）-> 自动远距脱战后继续完成开箱
do
    reset_env()
    local strategy = {val = "escape"}
    local ctx = make_ctx(strategy)
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = true,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [10] = {kind = "chest", chest_type = "purple", x = 150, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {chest = true},
        chest_type = "purple",
        name = "每日紫宝箱",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3

    on_move_hook = function(kind)
        if kind == "escape_battle" then
            scene.in_battle = false
        end
    end

    auto_collect.tick(state, ctx, scene, 0.1, false, "战斗中")
    assert(#escape_battle_calls == 1, "开箱模式进战也应触发自动远距脱战")
    assert(burst_calls == 0, "默认安全脱战零伤害注入")

    -- 脱战后继续完成开箱（模拟二次扫图）
    for _ = 1, 100 do
        if not state.running then break end
        auto_collect.tick(state, ctx, scene, 0.2, not scene.in_battle, "")
        if state.await_scan and state.await_scan >= scene.scan_generation then
            scene.scan_generation = scene.scan_generation + 1
        end
    end
    assert(completed[10] == true, "开箱模式脱战后应继续开启宝箱 10")
    assert(not state.running and state.completed, "开箱模式应顺利完成: " .. tostring(state.message))
end

-- 场景 7：运行中热切换进战策略（escape <-> kill）即时生效
do
    reset_env()
    local strategy = {val = "escape"}
    local ctx = make_ctx(strategy)
    local state = {}
    assert(battle.strategy(ctx, state) == "escape", "初始应为 escape")
    strategy.val = "kill"
    assert(battle.strategy(ctx, state) == "kill", "运行中切换为 kill 应即时生效")
    strategy.val = "escape"
    assert(battle.strategy(ctx, state) == "escape", "运行中切回 escape 应即时生效")
end

-- 场景 8：安全脱战(escape)策略下，开箱顺手清理宝箱怪 -> 交互后等变身、仅对宝箱怪强制极速击杀并结算完成，再继续开紫箱
do
    reset_env()
    local strategy = {val = "escape"}
    local ctx = make_ctx(strategy)
    local mimic_spawned = false
    local mimic_killed = false
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = false,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [20] = {kind = "mimic", chest_type = "mimic", x = 10, y = 0, z = 0},
            [21] = {kind = "chest", chest_type = "purple", x = 40, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {chest = true, mimic = true},
        chest_type = "purple",
        name = "每日紫宝箱与宝箱怪",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3

    local mimic_enemy = {entity_id = 50022, name = "宝箱怪", special_type = 0, x = 10, y = 0, z = 0}
    enemies_fn = function()
        if scene.in_battle and not mimic_killed then
            return {mimic_enemy}, {}, {mimic_enemy}
        end
        return {}, {}, {}
    end
    burst_fn = function()
        mimic_killed = true
        scene.in_battle = false
        return "killed"
    end

    local spawn_delay = 0
    for _ = 1, 150 do
        if not state.running then break end
        -- 模拟点击宝箱怪后 0.6s 才变身进战（即使 completed[20] 已立刻置 true 也不得提前飞走）
        if state.current and state.current.phase == "mimic_spawn" and not mimic_spawned then
            spawn_delay = spawn_delay + 0.2
            if spawn_delay >= 0.6 then
                mimic_spawned = true
                scene.in_battle = true
            end
        end
        auto_collect.tick(state, ctx, scene, 0.2, not scene.in_battle, scene.in_battle and "战斗中" or "")
        if state.await_scan and state.await_scan >= scene.scan_generation then
            scene.scan_generation = scene.scan_generation + 1
        end
    end
    assert(mimic_spawned == true, "应等待宝箱怪变身进入战斗")
    assert(burst_calls == 1, "安全脱战策略下对主动触发的宝箱怪应强制走极速击杀，实际 burst_calls=" .. tostring(burst_calls))
    assert(mimic_killed == true, "宝箱怪应被击杀")
    assert(#escape_battle_calls == 0, "正常击杀宝箱怪后不应触发逃跑")
    assert(completed[21] == true, "清理完宝箱怪后应继续开启其余紫宝箱 21")
    assert(state.done == 2 and state.failed == 0, ("应完成 2 个且 0 失败，实际 done=%d failed=%d"):format(state.done, state.failed))
    assert(not state.running and state.completed, "开箱+宝箱怪任务应顺利完成: " .. tostring(state.message))
end

-- 场景 9：宝箱怪刷出特殊色奇波 -> 绝不调用 burst_kill，安全脱战跳过并继续开其余紫箱
do
    reset_env()
    local strategy = {val = "escape"}
    local ctx = make_ctx(strategy)
    local mimic_spawned = false
    local scene = {
        map_id = 101,
        mode = "world",
        in_battle = false,
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [30] = {kind = "mimic", chest_type = "mimic", x = 10, y = 0, z = 0},
            [31] = {kind = "chest", chest_type = "purple", x = 200, y = 0, z = 0},
        },
    }
    local state = {}
    auto_collect.start(state, {
        options = {chest = true, mimic = true},
        chest_type = "purple",
        name = "每日紫宝箱与宝箱怪",
        completed = "完成",
    }, scene)
    scene.scan_generation = 3

    local sp_mimic = {entity_id = 50023, name = "星彩宝箱怪", special_type = 4, x = 10, y = 0, z = 0}
    enemies_fn = function()
        if scene.in_battle then return {sp_mimic}, {sp_mimic}, {} end
        return {}, {}, {}
    end
    on_move_hook = function(kind)
        if kind == "escape_battle" then
            scene.in_battle = false
        end
    end

    for _ = 1, 150 do
        if not state.running then break end
        if state.current and state.current.phase == "mimic_spawn" and not mimic_spawned then
            mimic_spawned = true
            scene.in_battle = true
        end
        auto_collect.tick(state, ctx, scene, 0.2, not scene.in_battle, scene.in_battle and "战斗中" or "")
        if state.await_scan and state.await_scan >= scene.scan_generation then
            scene.scan_generation = scene.scan_generation + 1
        end
    end
    assert(burst_calls == 0, "特殊色宝箱怪严禁调用 burst_kill")
    assert(#escape_battle_calls == 1, "特殊色宝箱怪应触发安全脱战避开")
    assert(state.attempted[30] == true, "特殊色宝箱怪点位应永久跳过")
    assert(completed[31] == true, "跳过特殊色宝箱怪后应继续开启紫箱 31")
    assert(state.done == 1 and state.failed == 0, ("应完成紫箱 1 个，实际 done=%d failed=%d"):format(state.done, state.failed))
end

print("PASS test_battle_handling (9/9 scenarios passed)")
