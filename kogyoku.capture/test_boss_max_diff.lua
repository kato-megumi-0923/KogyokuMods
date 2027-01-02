-- test_boss_max_diff.lua / 离线单测：验证刷首领（首领巡回/综合含首领）自动切至最高已解锁世界等级与脱战兜底
local tour_runner_mod = require("tour_runner")

local function make_harness(init)
  init = init or {}
  local env = {
    diff_by_map = init.diff_by_map or { [100] = { cur = 2, max = 5 }, [101] = { cur = 2, max = 5 } },
    in_battle = init.in_battle == true,
    reject_in_place_once = init.reject_in_place_once == true,
    always_fail_req = init.always_fail_req == true,
    transit_map = init.transit_map or 200,
    req_log = {},
    transfer_log = {},
    tp_log = {},
    logs = {},
    cleared = 0,
    poll_state = nil,
  }

  local world = {
    id = init.world_id or 101,
    valid = true,
    loading = false,
    aoi_paused = false,
    x = 0, y = 0, z = 0,
    player_lv = 72,
    cards = {},
  }
  local runtime = {
    elapsed = 10.0,
    last_monsters = {},
    tp_since_cleanup = 0,
    tps_since_reload = 0,
  }
  local run = {
    active = true,
    mode = init.mode or "tour",
    phase = "travel",
    route = {
      { kind = "b", name = "炎鬃霸主", x = 551, y = 232, z = 115, pet = 500814 },
    },
    stop_idx = 1,
    pass_done = 0,
    max_passes = 3,
    caught = 0,
    killed = 0,
    missed = 0,
    released = 0,
    note = "",
    boss_diff = nil,
    boss_diff_checked = {},
    boss_worlds_done = {},
    map_first_stop = {},
    map_round_started = {},
    target_tries = {},
    target_cooldown_until = {},
    press_tries = {},
    press_zero_streak = {},
    press_started = {},
    press_last_hp = {},
    press_last_progress = {},
    kill_tries = {},
    kill_zero_streak = {},
    kill_started = {},
    kill_last_hp = {},
    kill_last_progress = {},
    killed_uuids = {},
    uncatchable_wait = {},
    approach_tries = {},
    dual_skip_logged = {},
  }

  local function call_bridge(_g, expr)
    local m_wid = expr:match("^world_diff_info%((%d+)%)$")
    if m_wid then
      local wid = tonumber(m_wid)
      local d = env.diff_by_map[wid]
      if not d then return "" end
      return string.format("%d|%d", d.cur, d.max)
    end
    if expr == "is_in_battle()" then
      return env.in_battle and "1|mainInBattle" or "0|"
    end
    local r_wid, r_lv = expr:match("^world_diff_req%((%d+),(%d+)%)$")
    if r_wid and r_lv then
      local wid, lv = tonumber(r_wid), tonumber(r_lv)
      env.req_log[#env.req_log + 1] = { map = wid, target = lv, on_map = world.id }
      if env.always_fail_req then
        return "err:mock_fail"
      end
      if env.reject_in_place_once and world.id == wid then
        env.reject_in_place_once = false
        env.poll_state = "error|10086|" .. tostring(env.diff_by_map[wid].cur)
        return "ok"
      end
      env.diff_by_map[wid].cur = lv
      env.poll_state = "done|" .. tostring(lv)
      return "ok"
    end
    local p_wid, p_lv = expr:match("^world_diff_poll%((%d+),(%d+)%)$")
    if p_wid and p_lv then
      if env.poll_state then return env.poll_state end
      local d = env.diff_by_map[tonumber(p_wid)]
      return string.format("pending|%d", d and d.cur or 0)
    end
    if expr == "world_diff_clear()" then
      env.cleared = env.cleared + 1
      env.poll_state = nil
      return "ok"
    end
    local pr_wid = expr:match("^pick_reload_city%((%d+)%)$")
    if pr_wid then
      return tostring(env.transit_map)
    end
    local tr_wid = expr:match("^transfer_map%((%d+)%)$")
    if tr_wid then
      local dest = tonumber(tr_wid)
      env.transfer_log[#env.transfer_log + 1] = dest
      world.id = dest
      env.in_battle = false
      return "ok"
    end
    if expr:match("^tp_start%(") then
      env.tp_log[#env.tp_log + 1] = expr
      return "ok"
    end
    return ""
  end

  local stopped_reason = nil
  local deps = {
    run = run,
    world = world,
    runtime = runtime,
    active_daily = { id = "" },
    planner = {
      node_map_ids = function() return {} end,
    },
    results = {
      progress = function() end,
      event = function() end,
      add_killed = function() end,
      set_killed = function() end,
    },
    config = {
      world_display_name = function(wid)
        if wid == 100 then return "新芽山谷" end
        if wid == 101 then return "弗利斯城邦" end
        if wid == 200 then return "夏露露村" end
        return "地图" .. tostring(wid)
      end,
      format_no_route_note = function() return "no_route" end,
    },
    world_state = {
      call_bridge = call_bridge,
      maybe_start_party_revive = function() return false end,
      finish_party_revive = function() end,
      read_party_health = function() return { known = true, dead = 0, alive = 3 } end,
      read_memory_stats = function() return nil end,
      format_mem_source = function() return "显存" end,
      is_boss_clear_tour = function(mode, opts)
        if mode == "boss" then return true end
        return mode == "tour" and opts and opts.tour_boss == true and not opts.tour_special and not opts.tour_dex and not opts.tour_species
      end,
      is_dex_only_tour = function() return false end,
      has_boss_in_run = function(mode, opts)
        if mode == "boss" then return true end
        return mode == "tour" and opts and (opts.tour_boss == true or opts.tour_mythical == true)
      end,
      scene_fully_settled = function() return world.valid and not world.loading end,
      begin_map_round = function() end,
      maybe_cleanup_assets = function() end,
      refresh_scan = function() end,
      format_countdown = function(s) return tostring(math.floor(s)) .. "s" end,
    },
    stop_run = function(_g, reason)
      stopped_reason = reason
      run.active = false
      run.phase = "idle"
    end,
    maybe_start_vram_reload = function() return false end,
    WORK_REFRESH_QUERY_GAP = 5,
    CLEANUP_EVERY_TPS = 10,
    VRAM_CHECK_GAP = 15,
    VRAM_RELOAD_COOLDOWN = 300,
    CATCH_APPROACH_MAX_TRIES = 3,
  }

  local tr = tour_runner_mod.init(deps)
  local ctx = {
    log = function(msg) env.logs[#env.logs + 1] = msg end,
  }

  local function tick(opts, dt)
    runtime.elapsed = runtime.elapsed + (dt or 0.5)
    tr.step_run({}, ctx, opts)
  end

  return { env = env, world = world, runtime = runtime, run = run, tick = tick, stopped = function() return stopped_reason end }
end

local boss_opts = {
  mode = "tour",
  tour_boss = true,
  tour_mythical = false,
  tour_special = false,
  tour_dex = false,
  tour_species = false,
  boss_max_diff = true,
  dual_map = true,
  keep_one_hp = false,
  catch_limit = 0,
  settle_sec = 2.0,
  stay_sec = 8.0,
}

-- 场景 1：弗利斯城邦世界 2 < 最高世界 5（非战斗中），自动原地切换至世界 5 后再开始传送打首领
do
  local h = make_harness({ world_id = 101, diff_by_map = { [101] = { cur = 2, max = 5 } } })
  h.tick(boss_opts, 0.5) -- travel -> 检测低难度 -> 进入 boss_diff
  assert(h.run.phase == "boss_diff", "应先进入 boss_diff 阶段")
  assert(#h.env.tp_log == 0, "切难度完成前不应发传送打首领")
  h.tick(boss_opts, 0.5) -- check_battle -> request
  assert(#h.env.req_log == 1 and h.env.req_log[1].map == 101 and h.env.req_log[1].target == 5, "应向图 101 请求切至 Lv.5")
  h.tick(boss_opts, 0.5) -- wait_rsp -> done -> settle
  assert(h.env.diff_by_map[101].cur == 5, "图 101 应已升至 Lv.5")
  h.tick(boss_opts, 3.0) -- settle 完成 -> 回到 travel
  assert(h.run.phase == "travel", "切完稳定后应回到 travel")
  assert(h.run.boss_diff_checked[101] == true, "应标记图 101 已完成难度校验")
  h.tick(boss_opts, 0.5) -- travel 正式发起传送，不再重复切难度
  assert(#h.env.req_log == 1, "不应重复发切难度请求")
  assert(#h.env.tp_log == 1, "切完最高世界等级后应正常传送打首领")
end

-- 场景 2：已处于最高世界等级 Lv.5，零切难度请求直接开始传送
do
  local h = make_harness({ world_id = 100, diff_by_map = { [100] = { cur = 5, max = 5 } } })
  h.tick(boss_opts, 0.5)
  assert(#h.env.req_log == 0, "已最高等级不应发起切换请求")
  assert(h.run.boss_diff_checked[100] == true, "应标记已校验")
  assert(#h.env.tp_log == 1, "应直接发起传送")
end

-- 场景 3：战斗中启动刷首领 -> 先传夏露露村(200)脱战 -> 切图 101 至 Lv.5 -> 返回图 101 稳定 -> 开刷
do
  local h = make_harness({ world_id = 101, in_battle = true, diff_by_map = { [101] = { cur = 2, max = 5 } } })
  h.tick(boss_opts, 0.5) -- 进入 boss_diff
  h.tick(boss_opts, 0.5) -- check_battle 检测到战斗中 -> transit_out 到 200
  assert(h.env.transfer_log[1] == 200, "战斗中应先传往安全图 200 脱战")
  assert(#h.env.req_log == 0, "脱战前不应发切难度请求")
  h.tick(boss_opts, 0.5) -- 到达 200 记录 arrived_at
  h.tick(boss_opts, 2.0) -- 脱战 settle 满足 -> request
  assert(#h.env.req_log == 1 and h.env.req_log[1].map == 101 and h.env.req_log[1].target == 5, "脱战后应切换原地图 101 至 Lv.5")
  h.tick(boss_opts, 0.5) -- wait_rsp -> done -> transit_back 到 101
  assert(h.env.transfer_log[2] == 101, "切完难度后应返回原地图 101")
  h.tick(boss_opts, 0.5) -- 返回 101 记录 back_arrived_at
  h.tick(boss_opts, 2.5) -- 返回稳定 -> 回到 travel
  assert(h.run.phase == "travel" and h.world.id == 101 and h.env.diff_by_map[101].cur == 5, "应回到 101 并升至 Lv.5")
  h.tick(boss_opts, 0.5)
  assert(#h.env.tp_log == 1, "返回稳定后应正式开始传送")
end

-- 场景 4：原地切难度被服务器拒绝 -> 自动跨图脱战重试并成功返回
do
  local h = make_harness({ world_id = 101, reject_in_place_once = true, diff_by_map = { [101] = { cur = 2, max = 5 } } })
  h.tick(boss_opts, 0.5) -- travel -> boss_diff
  h.tick(boss_opts, 0.5) -- check_battle -> request（原地第一次）
  h.tick(boss_opts, 0.5) -- wait_rsp 收到 error -> 自动触发 transit_out 到 200
  assert(h.env.transfer_log[1] == 200, "原地被拒后应自动传往 200 脱战")
  h.tick(boss_opts, 0.5) -- 到达 200
  h.tick(boss_opts, 2.0) -- 脱战后重新 request
  assert(#h.env.req_log == 2 and h.env.req_log[2].on_map == 200, "应在脱战图发起第二次切难度")
  h.tick(boss_opts, 0.5) -- wait_rsp done -> transit_back 到 101
  h.tick(boss_opts, 0.5) -- 回到 101
  h.tick(boss_opts, 2.5) -- 稳定 -> travel
  assert(h.run.phase == "travel" and h.env.diff_by_map[101].cur == 5, "脱战重试后应成功升至 Lv.5")
end

-- 场景 5：双图独立校验（先在图 100 已满级，跨图到图 101 发现是世界 2 -> 自动把图 101 升至世界 5）
do
  local h = make_harness({
    world_id = 100,
    diff_by_map = { [100] = { cur = 5, max = 5 }, [101] = { cur = 2, max = 5 } },
  })
  h.tick(boss_opts, 0.5) -- 图 100 已满级，直接传送
  assert(h.run.boss_diff_checked[100] == true and #h.env.req_log == 0)
  -- 模拟双图切换进入图 101，新路线回到 travel
  h.world.id = 101
  h.run.phase = "travel"
  h.run.stop_idx = 1
  h.tick(boss_opts, 0.5) -- 检测图 101 为 Lv.2 < Lv.5 -> 切入 boss_diff
  assert(h.run.phase == "boss_diff", "切入图 101 后应自动检测并升至最高等级")
  h.tick(boss_opts, 0.5) -- request 101 -> 5
  h.tick(boss_opts, 0.5) -- wait_rsp done -> settle
  h.tick(boss_opts, 3.0) -- settle -> travel
  assert(h.env.diff_by_map[101].cur == 5 and h.run.phase == "travel", "图 101 应已自动切至 Lv.5")
end

-- 场景 6：关闭开关 boss_max_diff = false 时不切难度
do
  local opts_off = {}
  for k, v in pairs(boss_opts) do opts_off[k] = v end
  opts_off.boss_max_diff = false
  local h = make_harness({ world_id = 101, diff_by_map = { [101] = { cur = 2, max = 5 } } })
  h.tick(opts_off, 0.5)
  assert(#h.env.req_log == 0 and h.env.diff_by_map[101].cur == 2, "关闭开关时不应切换世界等级")
  assert(#h.env.tp_log == 1, "应直接传送")
end

-- 场景 7：切难度失败时安全降级继续，绝不卡死
do
  local h = make_harness({ world_id = 101, always_fail_req = true, diff_by_map = { [101] = { cur = 2, max = 5 } } })
  h.tick(boss_opts, 0.5) -- travel -> boss_diff
  h.tick(boss_opts, 0.5) -- check_battle -> request 失败 -> finish_boss_diff(false) -> 回到 travel
  assert(h.run.phase == "travel" and h.run.boss_diff_checked[101] == true, "失败后应标记已检查并降级回 travel")
  assert(h.stopped() == nil, "切难度失败不应停止巡回")
  h.tick(boss_opts, 0.5)
  assert(#h.env.tp_log == 1, "降级后应正常传送打首领")
end

-- 场景 8：校验 game_bridge.lua 内嵌脚本包含新增桥接函数且 M._ver >= 51
do
  local f = assert(io.open("game_bridge.lua", "r"))
  local src = f:read("*a")
  f:close()
  assert(src:find("function M.is_in_battle()", 1, true), "缺少 M.is_in_battle")
  assert(src:find("function M.world_diff_info(map_id)", 1, true), "缺少 M.world_diff_info")
  assert(src:find("function M.world_diff_req(map_id, target_lv)", 1, true), "缺少 M.world_diff_req")
  assert(src:find("function M.world_diff_poll(map_id, target_lv)", 1, true), "缺少 M.world_diff_poll")
  assert(src:find("function M.world_diff_clear()", 1, true), "缺少 M.world_diff_clear")
  local ver = tonumber(src:match("M%._ver%s*=%s*(%d+)")) or 0
  assert(ver >= 51, "game_bridge 版本号应递增到 >= 51")
end

print("PASS test_boss_max_diff (8 scenarios)")
