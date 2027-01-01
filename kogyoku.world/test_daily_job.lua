-- test_daily_job.lua / 验证 kogyoku.world 的 RunOnce Job 协议与动作解析
local dj = require("daily_job")

local now_ts = 1798600200
local files = {
  ["daily_job.ini"] = table.concat({
    "[job]",
    "id=daily_20261230_wld1",
    "action=start",
    "run_once=true",
    "created_at=1798600150",
    "",
    "[options]",
    "cross_world=true",
    "egg_tiers=4,5",
    "chest_scope=purple",
    "gather_items=true",
    "gather_trees=false",
    "gather_mining=false",
    "gather_attack=false",
    "gather_shrubs=false",
  }, "\n"),
}
local base_opts = {
  cross_world = false,
  chest_scope = "all",
  gather_items = false,
  gather_trees = false,
  gather_mining = false,
  gather_attack = false,
  gather_shrubs = false,
}
local ctx = {
  now = function() return now_ts end,
  read_state = function(name) return files[name] end,
  write_state = function(name, content) files[name] = content end,
  setting = function(k, def)
    if base_opts[k] ~= nil then return base_opts[k] end
    return def
  end,
}

local job = dj.poll_file(ctx, "")
assert(job and job.id == "daily_20261230_wld1")
local eff = dj.wrap_ctx(ctx, job.options)
assert(eff.setting("cross_world", false) == true)
assert(base_opts.cross_world == false)

local acts = dj.resolve_world_actions(eff)
assert(#acts == 3 and acts[1] == "egg_start" and acts[2] == "chest_start" and acts[3] == "gather_start")

-- 仅采集物资（不含蛋与宝箱）
local eff2 = dj.wrap_ctx(ctx, {
  egg_tiers = "",
  egg_collect_nests = "false",
  chest_scope = "none",
  gather_items = "true",
  gather_trees = "false",
  gather_mining = "false",
  gather_attack = "false",
})
local acts2 = dj.resolve_world_actions(eff2)
assert(#acts2 == 1 and acts2[1] == "gather_start")

-- 显式 daily_actions 优先
local eff3 = dj.wrap_ctx(ctx, { daily_actions = "chest_start,egg_start" })
local acts3 = dj.resolve_world_actions(eff3)
assert(#acts3 == 2 and acts3[1] == "chest_start" and acts3[2] == "egg_start")

-- 新版顶部多选 task_egg / task_chest / task_gather 优先（单方案一次勾选多项）
local eff4 = dj.wrap_ctx(ctx, {
  task_egg = "true",
  task_chest = "false",
  task_gather = "true",
})
local acts4 = dj.resolve_world_actions(eff4)
assert(#acts4 == 2 and acts4[1] == "egg_start" and acts4[2] == "gather_start")

local eff5 = dj.wrap_ctx(ctx, {
  task_egg = "true",
  task_chest = "true",
  task_gather = "true",
})
local acts5 = dj.resolve_world_actions(eff5)
assert(#acts5 == 3 and acts5[1] == "egg_start" and acts5[2] == "chest_start" and acts5[3] == "gather_start")

local eff6 = dj.wrap_ctx(ctx, {
  task_egg = "false",
  task_chest = "false",
  task_gather = "false",
})
local acts6 = dj.resolve_world_actions(eff6)
assert(#acts6 == 0)

-- 已写终态回执的旧 job_id 即使未超过 2 小时也不应被重启/重载重放
local st = dj.new_state()
assert(dj.write_result(st, ctx, "daily_20261230_wld1", "done", "", "已完成", "已完成", "") == true)
assert(dj.poll_file(ctx, "") == nil)
-- 换新 job_id 时仍可正常接单
files["daily_job.ini"] = "[job]\nid=daily_20261230_wld2\naction=start\ncreated_at=1798600190\n"
local job2 = dj.poll_file(ctx, "")
assert(job2 and job2.id == "daily_20261230_wld2")
-- 超过 2 小时的过期任务应忽略
files["daily_job.ini"] = "[job]\nid=daily_20261230_stale\naction=start\ncreated_at=1798500000\n"
assert(dj.poll_file(ctx, "") == nil)

print("PASS test_daily_job (kogyoku.world)")
