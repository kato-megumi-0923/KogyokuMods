-- test_daily_job.lua / 验证 kogyoku.capture 的 RunOnce Job 协议解析、内存覆写隔离与回执防抖
local dj = require("daily_job")

local now_ts = 1798600100
local files = {
  ["daily_job.ini"] = table.concat({
    "[job]",
    "id=daily_20261230_abcd",
    "action=start",
    "run_once=true",
    "created_at=1798600050",
    "",
    "[options]",
    "mode=route",
    "max_passes=1",
    "shiny_prismatic=true",
    "keep_one_hp=false",
  }, "\n"),
}
local writes = 0
local base_opts = {
  mode = "work",
  max_passes = 0,
  shiny_prismatic = false,
  keep_one_hp = true,
  fallback_key = "kept_from_ini",
}

local ctx = {
  now = function() return now_ts end,
  read_state = function(name) return files[name] end,
  write_state = function(name, content)
    files[name] = content
    writes = writes + 1
  end,
  setting = function(k, def)
    if base_opts[k] ~= nil then return base_opts[k] end
    return def
  end,
}

-- 1. 解析新鲜任务文件
local job = dj.poll_file(ctx, "")
assert(job and job.id == "daily_20261230_abcd" and job.action == "start" and job.run_once == true)
assert(job.options.mode == "route" and job.options.max_passes == "1")

-- 2. 内存代理覆盖不影响原始 base_opts（options.ini 零改动）
local wrapped = dj.wrap_ctx(ctx, job.options)
assert(wrapped.setting("mode", "nearby") == "route")
assert(wrapped.setting("max_passes", 0) == 1)
assert(wrapped.setting("shiny_prismatic", false) == true)
assert(wrapped.setting("keep_one_hp", true) == false)
assert(wrapped.setting("fallback_key", "") == "kept_from_ini")
assert(base_opts.mode == "work" and base_opts.keep_one_hp == true)

-- 3. 过期超过 2 小时的未激活旧任务应自动忽略
files["daily_job.ini"] = "[job]\nid=old_1\naction=start\ncreated_at=1798500000\n"
assert(dj.poll_file(ctx, "") == nil)

-- 4. 回执写出与相同内容防抖
local st = dj.new_state()
assert(dj.write_result(st, ctx, "daily_20261230_abcd", "running", "world_100", "巡回中 3/10", "已抓 2 只", "") == true)
assert(writes == 1)
assert(files["daily_job_result.json"]:find('"job_id":"daily_20261230_abcd"', 1, true))
assert(files["daily_job_result.json"]:find('"state":"running"', 1, true))
-- 相同回执不重复写盘
assert(dj.write_result(st, ctx, "daily_20261230_abcd", "running", "world_100", "巡回中 3/10", "已抓 2 只", "") == false)
assert(writes == 1)
-- 状态变化立即写盘
assert(dj.write_result(st, ctx, "daily_20261230_abcd", "done", "", "完成", "已抓 5 只", "") == true)
assert(writes == 2)

-- 5. 已写入终态回执的同 job_id 即使未超时也不应被重启/重载重放
files["daily_job.ini"] = "[job]\nid=daily_20261230_abcd\naction=start\ncreated_at=1798600090\n"
assert(dj.poll_file(ctx, "") == nil)
-- 新 job_id 可正常接单
files["daily_job.ini"] = "[job]\nid=daily_20261230_efgh\naction=start\ncreated_at=1798600095\n"
local job_next = dj.poll_file(ctx, "")
assert(job_next and job_next.id == "daily_20261230_efgh")

print("PASS test_daily_job (kogyoku.capture)")
