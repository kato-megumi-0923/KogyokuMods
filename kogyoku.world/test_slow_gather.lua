-- test_slow_gather.lua / 验证 kogyoku.world 采集速度三档模式（绿玩/常规/急速）、热切换与一键每日方案隔离
local saved_os = _G.os
_G.os = nil -- 模拟插件宿主沙盒（无 os 表）

local logs = {}
local player_pos = {x = 0, y = 0, z = 0}
local completed = {}
local in_flight = {}
local interact_times = {}
local sim_time = 0
local max_concurrent = 0

local function count_keys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- Mock 依赖模块
package.loaded["targets"] = {
    default_range = 5000,
    default_nearby_range = 350,
}
package.loaded["egg_filter"] = {
    from_settings = function() return {wild_enabled = false, nests_enabled = false} end,
    describe = function() return "奇波蛋" end,
    matches = function() return false end,
}
package.loaded["gather_catalog"] = {
    parse_selection = function() return nil end,
    matches_selection = function() return false end,
}
package.loaded["collect_combat"] = {}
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
    move = function(_, target, _, search)
        if search and search.before_move then
            local r = search.before_move()
            if r then return nil, r end
        end
        player_pos = {x = target.x, y = target.y, z = target.z}
        local plan = {anchor = {x = target.x, y = target.y, z = target.z}, position = {x = target.x, y = target.y, z = target.z}}
        if search and search.on_move then search.on_move(plan) end
        return plan
    end,
    teleport = function(_, target, _, search)
        player_pos = {x = target.x, y = target.y, z = target.z}
        local plan = {anchor = {x = target.x, y = target.y, z = target.z}, position = {x = target.x, y = target.y, z = target.z}}
        if search and search.on_move then search.on_move(plan) end
        return plan
    end,
    interact = function(_, id)
        in_flight[id] = sim_time + 0.15
        local cur = count_keys(in_flight)
        if cur > max_concurrent then max_concurrent = cur end
        interact_times[#interact_times + 1] = {id = id, at = sim_time}
        return "sent_quick"
    end,
    complete = function(_, id)
        if completed[id] then return true end
        local done_at = in_flight[id]
        if done_at and sim_time >= done_at then
            in_flight[id] = nil
            completed[id] = true
            return true
        end
        return false
    end,
}

local auto_collect = require("auto_collect")
local daily_job = require("daily_job")
local one_click = require("one_click")

local function make_scene()
    return {
        map_id = 1001,
        mode = "world",
        scan_generation = 2,
        g = {get = function(obj, k) return obj[k] end},
        units = {
            [1] = {kind = "gather", category = "gather_items", spawner_id = 101, x = 2, y = 0, z = 0},
            [2] = {kind = "gather", category = "gather_items", spawner_id = 101, x = 10, y = 0, z = 0},
            [3] = {kind = "gather", category = "gather_items", spawner_id = 101, x = 20, y = 0, z = 0},
            [4] = {kind = "gather", category = "gather_items", spawner_id = 101, x = 30, y = 0, z = 0},
        },
    }
end

local function run_sim(initial_mode, switch_after_done, switch_to_mode)
    logs, completed, in_flight, interact_times = {}, {}, {}, {}
    player_pos = {x = 0, y = 0, z = 0}
    sim_time, max_concurrent = 0, 0
    local cur_mode = initial_mode
    local ctx = {
        world_ready = function() return true end,
        log = function(msg) logs[#logs + 1] = msg end,
        setting = function(k, def)
            if k == "gather_speed_mode" then return cur_mode end
            return def
        end,
    }
    local scene = make_scene()
    local state = {}
    local mode = {
        options = {gather = {gather_items = true}, gather_speed_mode = initial_mode},
        name = "野外采集物",
        completed = "完成",
    }
    auto_collect.start(state, mode, scene)
    scene.scan_generation = 3

    local dt = 0.05
    local saw_tag = {}
    for _ = 1, 1000 do
        if not state.running then break end
        sim_time = sim_time + dt
        if switch_after_done and state.done >= switch_after_done then
            cur_mode = switch_to_mode
        end
        auto_collect.tick(state, ctx, scene, dt, true, "")
        if state.message then
            for _, tag in ipairs({"绿玩", "常规", "急速"}) do
                if state.message:find("（" .. tag .. "）", 1, true) then
                    saw_tag[tag] = true
                end
            end
        end
    end
    return {
        done = state.done,
        failed = state.failed,
        elapsed = sim_time,
        max_concurrent = max_concurrent,
        interact_times = interact_times,
        saw_tag = saw_tag,
        logs = logs,
    }
end

local function has_log(res, sub)
    for _, line in ipairs(res.logs) do
        if line:find(sub, 1, true) then return true end
    end
    return false
end

-- 1. 急速模式：允许流水线并发，速度最快
local turbo = run_sim("turbo")
assert(turbo.done == 4 and turbo.failed == 0, "turbo should collect all 4 points")
assert(turbo.max_concurrent >= 2, "turbo should allow pipeline concurrency, got " .. turbo.max_concurrent)
assert(turbo.saw_tag["急速"], "turbo progress should show （急速）")
assert(has_log(turbo, "一键采集统计（急速模式）"), "turbo perf log should tag 急速模式")

-- 2. 常规模式：单并发逐点确认 + 轻度停顿（明显慢于急速，但远快于绿玩）
local normal = run_sim("normal")
assert(normal.done == 4 and normal.failed == 0, "normal should collect all 4 points")
assert(normal.max_concurrent == 1, "normal must keep max_concurrent=1, got " .. normal.max_concurrent)
assert(normal.saw_tag["常规"], "normal progress should show （常规）")
assert(has_log(normal, "一键采集统计（常规模式）"), "normal perf log should tag 常规模式")
assert(normal.elapsed > turbo.elapsed + 1.0,
    ("normal (%.2fs) should be slower than turbo (%.2fs)"):format(normal.elapsed, turbo.elapsed))

-- 3. 绿玩模式：单并发 + 较长随机停顿（显著慢于常规）
local green = run_sim("green")
assert(green.done == 4 and green.failed == 0, "green should collect all 4 points")
assert(green.max_concurrent == 1, "green must keep max_concurrent=1, got " .. green.max_concurrent)
assert(green.saw_tag["绿玩"], "green progress should show （绿玩）")
assert(has_log(green, "一键采集统计（绿玩模式）"), "green perf log should tag 绿玩模式")
assert(green.elapsed > normal.elapsed + 2.5,
    ("green (%.2fs) should be noticeably slower than normal (%.2fs)"):format(green.elapsed, normal.elapsed))

-- 4. 运行中热切换：绿玩 -> 急速，立刻提速收尾
local hot = run_sim("green", 1, "turbo")
assert(hot.done == 4 and hot.failed == 0, "hot-switch should collect all 4 points")
assert(hot.saw_tag["绿玩"] and hot.saw_tag["急速"], "hot-switch should reflect both tags")
assert(hot.elapsed < green.elapsed - 2.0,
    ("hot-switch (%.2fs) should finish much faster than full green (%.2fs)"):format(hot.elapsed, green.elapsed))

-- 5. 一键每日方案锁定覆盖 + 旧配置 slow_gather 兼容
local base_ctx = {
    setting = function(k, def)
        if k == "gather_speed_mode" then return "normal" end
        if k == "gather_items" then return true end
        return def
    end,
}
local eff_ctx = daily_job.wrap_ctx(base_ctx, {gather_speed_mode = "turbo"})
local q = one_click.new(base_ctx, "r1")
assert(one_click.enqueue_direct(q, eff_ctx, "gather_start") == true)
local opts = q.pending[1].options.options
assert(opts.gather_speed_mode == "turbo" and opts.gather_speed_locked == "turbo", "daily_job should lock gather_speed_mode")

local legacy_ctx = {
    setting = function(k, def)
        if k == "gather_speed_mode" then return "" end
        if k == "slow_gather" then return true end
        if k == "gather_items" then return true end
        return def
    end,
}
local q2 = one_click.new(legacy_ctx, "r2")
assert(one_click.enqueue_direct(q2, legacy_ctx, "gather_start") == true)
assert(q2.pending[1].options.options.gather_speed_mode == "green", "legacy slow_gather=true should map to green")

_G.os = saved_os
print(string.format("PASS test_slow_gather (turbo=%.2fs conc=%d | normal=%.2fs conc=%d | green=%.2fs conc=%d | hot=%.2fs)",
    turbo.elapsed, turbo.max_concurrent, normal.elapsed, normal.max_concurrent,
    green.elapsed, green.max_concurrent, hot.elapsed))
