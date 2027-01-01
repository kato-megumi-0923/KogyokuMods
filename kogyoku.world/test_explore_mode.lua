-- test_explore_mode.lua / 验证「探索」模式（乌咪 / 星瞳）队列、跨图、每日联动与自动收集闭环

local function make_ctx(values)
    local logs = {}
    return {
        setting = function(k, def)
            if values[k] ~= nil then return values[k] end
            return def
        end,
        world_ready = function() return true end,
        log = function(msg) logs[#logs + 1] = tostring(msg) end,
        write_state = function() end,
        logs = logs,
    }
end

-- 1. one_click 顶栏多选：勾选探索（乌咪 + 星瞳 / 仅乌咪 / 仅星瞳 / 全关）
local one_click = require("one_click")
local cross_world = require("cross_world")
local daily_job = require("daily_job")

local ctx_both = make_ctx({
    revision = "r2",
    action = "collect_start",
    task_egg = false,
    task_chest = false,
    task_gather = false,
    task_explore = true,
    explore_wumi = true,
    explore_star = true,
})
local q1 = one_click.new(ctx_both, "r1")
one_click.capture(q1, ctx_both, nil)
assert(#q1.pending == 1 and q1.pending[1].action == "explore_start", "应入队 explore_start")
assert(q1.pending[1].options.options.wumi == true and q1.pending[1].options.options.star == true, "应同时开启乌咪与星瞳")
assert(q1.pending[1].options.name == "乌咪与星瞳", "名称应为乌咪与星瞳")

local ctx_wumi_only = make_ctx({
    revision = "r2",
    action = "collect_start",
    task_egg = false,
    task_chest = false,
    task_gather = false,
    task_explore = true,
    explore_wumi = true,
    explore_star = false,
})
local q2 = one_click.new(ctx_wumi_only, "r1")
one_click.capture(q2, ctx_wumi_only, nil)
assert(#q2.pending == 1 and q2.pending[1].options.options.wumi == true and q2.pending[1].options.options.star == false)
assert(q2.pending[1].options.name == "乌咪")

local ctx_star_only = make_ctx({
    revision = "r2",
    action = "collect_start",
    task_egg = true,
    task_chest = false,
    task_gather = false,
    task_explore = true,
    explore_wumi = false,
    explore_star = true,
})
local q3 = one_click.new(ctx_star_only, "r1")
one_click.capture(q3, ctx_star_only, nil)
assert(#q3.pending == 2 and q3.pending[1].action == "egg_start" and q3.pending[2].action == "explore_start")
assert(q3.pending[2].options.options.wumi == false and q3.pending[2].options.options.star == true)
assert(q3.pending[2].options.name == "星瞳")

-- 2. 跨图轮巡路线包含 explore_start（100 -> 101 -> 200）
assert(cross_world.next_map("explore_start", 100, { [100] = true }) == 101)
assert(cross_world.next_map("explore_start", 101, { [100] = true, [101] = true }) == 200)
assert(cross_world.next_map("explore_start", 200, { [100] = true, [101] = true, [200] = true }) == nil)

-- 3. daily_job 一键每日支持 task_explore 与显式 explore_start
local base_ctx = make_ctx({})
local eff1 = daily_job.wrap_ctx(base_ctx, {
    task_egg = "false",
    task_chest = "false",
    task_gather = "false",
    task_explore = "true",
})
local acts1 = daily_job.resolve_world_actions(eff1)
assert(#acts1 == 1 and acts1[1] == "explore_start", "daily_job 应解析出 explore_start")

local eff2 = daily_job.wrap_ctx(base_ctx, {
    daily_actions = "chest_start,explore_start",
})
local acts2 = daily_job.resolve_world_actions(eff2)
assert(#acts2 == 2 and acts2[1] == "chest_start" and acts2[2] == "explore_start")

-- 4. auto_collect 端到端冒烟：同时收集 1 只乌咪 + 1 颗星瞳并正常完成
local completed_ids = {}
local interacted_ids = {}
local moved_to = {}

package.loaded["collect_actions"] = {
    ready = function() return true end,
    idle = function() return true end,
    swimming = function() return false end,
    airborne = function() return false end,
    suppress_idle = function() return { personal_playing = function() return false end, release = function() end } end,
    complete = function(_, id) return completed_ids[id] == true end,
    move = function(_, target, id)
        moved_to[#moved_to + 1] = id
        return { anchor = target, position = { x = target.x, y = target.y, z = target.z }, grounded = true }
    end,
    teleport = function(_, target, id)
        moved_to[#moved_to + 1] = id
        return { anchor = target, position = { x = target.x, y = target.y, z = target.z }, grounded = true }
    end,
    face = function() return false end,
    interact = function(_, id)
        interacted_ids[id] = true
        completed_ids[id] = true
        return "sent"
    end,
}
package.loaded["collect_placement"] = {
    direct_move_range = 500,
    should_teleport = function() return false end,
}
package.loaded["collect_combat"] = {}
package.loaded["world"] = {
    map_id = function(s) return s.map_id end,
    player = function(s) return s.player_pos end,
    note_pickup = function(s, id)
        if s.units then s.units[id] = nil end
    end,
    frame_expired = function() return false end,
}
package.loaded["auto_collect"] = nil
local auto_collect = require("auto_collect")

local fake_scene = {
    map_id = 100,
    scan_generation = 1,
    player_pos = { x = 0, y = 0, z = 0 },
    g = {
        get = function(obj, field) return obj[field] end,
    },
    units = {
        [300044] = { kind = "wumi", x = 1, y = 0, z = 0 },
        [400271] = { kind = "star", x = 2, y = 0, z = 0 },
    },
}

local st = { running = false }
local mode = q1.pending[1].options
auto_collect.start(st, mode, fake_scene)
fake_scene.scan_generation = 2

local fake_ctx = make_ctx({})
for _ = 1, 80 do
    if not st.running then break end
    if st.current and st.current.target then
        -- 模拟角色已到达当前目标坐标
        fake_scene.player_pos = { x = st.current.target.x, y = st.current.target.y, z = st.current.target.z }
    end
    auto_collect.tick(st, fake_ctx, fake_scene, 0.4, true)
    if st.await_scan and st.await_scan >= fake_scene.scan_generation then
        fake_scene.scan_generation = fake_scene.scan_generation + 1
    end
end

assert(not st.running and st.completed == true, "探索模式应正常完成收工: " .. tostring(st.message))
assert(st.done == 2 and st.failed == 0, ("应收集 2 项(乌咪+星瞳)，实际 done=%d failed=%d"):format(st.done, st.failed))
assert(interacted_ids[300044] and interacted_ids[400271], "乌咪与星瞳都应触发收集")

print("PASS test_explore_mode (kogyoku.world)")
