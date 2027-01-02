-- kogyoku.capture / 奇波刷怪星结（外置合并版）
-- 合并整合：RouteCapture + BossKibo + WorkKibo + RarityScan + CaptureBook + KeepOneHp
-- 仅作为手动导入的外置模组使用，所有修改（锁血/在途星结）在停止或离图时立即清理。

local BRIDGE_SRC = require("game_bridge")
local planner = require("planner")
local results = require("results")
local grind_targets = require("grind_targets")
local grind_world = require("grind_world")
local grind_respawn = require("grind_respawn")
local daily_job = require("daily_job")

local mod = { manages_status = true }

local TICK_GAP = 0.25
local IDLE_TICK_GAP = 1.5
local IDLE_KEEP_HP_TICK_GAP = 0.8
local OPTS_GAP = 1.0
local ACTION_CHECK_GAP = 0.25
local READY_GAP_ACTIVE = 0.25
local READY_GAP_IDLE = 0.5
local SCAN_GAP = 1.2
local IDLE_SCAN_GAP = 4.0
local WORK_REFRESH_QUERY_GAP = 10 -- 工作奇波等待刷新时查询全图点位状态的间隔（秒）
local KEEP_HP_GAP = 0.8
local KEEP_HP_GAP_ACTIVE = 0.20
local UPKEEP_GAP = 2.0
local POPUP_DISMISS_GAP = 0.5
local CLEANUP_EVERY_TPS = 10
local VRAM_CHECK_GAP = 30.0
local VRAM_RELOAD_COOLDOWN = 600.0
local VRAM_RELOAD_MIN_TPS = 5
local VRAM_RELOAD_MIN_GROWTH_MB = 512.0
local VRAM_RELOAD_OUT_TIMEOUT = 45.0
local CATCH_APPROACH_MAX_TRIES = 2
local RELEASE_BATCH_MIN = 6
local UPKEEP_DRAIN_SEC = 25.0
local GLOBAL_RECONNECT_WAIT_MAX = 105.0
local GLOBAL_RECONNECT_POLL_GAP = 0.8
local RELOAD_SENTINEL = "__KOGYOKU_CAPTURE_RELOAD__"

-- 一键刷怪（grind）与大世界 Alt+右键 快捷击杀子引擎（按需加载）
local grind_mods = {}
local grind_scene = nil
local grind_state = { running = false }
local grind_respawn_store = grind_respawn.new()
local kibo_hk = nil
local last_grind_craft_at = -999
local grind_lock_check_at = 0

-- 共享单帧预算（留出宿主 100 ms 预算余量），供战斗爆发/扫描平滑让出
local GRIND_FRAME_BUDGET = 0.050
local grind_frame = nil
local function grind_frame_now()
  if not grind_frame or not grind_frame.g or not grind_frame.g.find then return nil end
  if grind_frame.time_class == nil then
    grind_frame.time_class = grind_frame.g.find("UnityEngine", "Time") or false
  end
  if not grind_frame.time_class then return nil end
  local ok, t = pcall(grind_frame.g.invoke, grind_frame.time_class, "get_realtimeSinceStartup", {})
  return ok and type(t) == "number" and t or nil
end

local function grind_frame_expired()
  if not grind_frame then return false end
  if grind_frame.spent then return true end
  if not grind_frame.deadline then return false end
  local now = grind_frame_now()
  grind_frame.spent = not now or now >= grind_frame.deadline
  return grind_frame.spent
end

local function budget_exceeded(reason)
  local text = tostring(reason)
  return text:find("Lua callback exceeded CPU budget", 1, true) ~= nil
    or text:find("Lua callback exceeded wall-clock guard", 1, true) ~= nil
    or text:find("Lua callback exceeded its 100 ms execution budget", 1, true) ~= nil
end

local function load_grind_mod(ctx, name)
  if grind_mods[name] ~= nil then return grind_mods[name] end
  local ok, res = pcall(require, name)
  if not ok then
    if ctx and ctx.log then
      ctx.log("刷怪模块加载失败(" .. name .. ") · " .. tostring(res))
    end
    if not budget_exceeded(res) then grind_mods[name] = false end
    return nil
  end
  grind_mods[name] = res
  return res
end

local function ensure_grind_modules(ctx)
  for _, name in ipairs({ "kibo_actions", "kibo_session", "auto_kibo", "kibo_hotkey" }) do
    if not load_grind_mod(ctx, name) then return false end
  end
  if not kibo_hk and grind_mods.kibo_hotkey then
    kibo_hk = grind_mods.kibo_hotkey.new()
  end
  return true
end

local function format_lock_owner_name(owner)
  owner = tostring(owner or "")
  if owner == "kogyoku.world" then return "大世界探索采集" end
  if owner == "kogyoku.teleport" then return "追踪传送" end
  if owner == "kogyoku.gather" then return "大世界采集助手" end
  if owner == "kogyoku.capture" then return "奇波刷怪星结" end
  if owner == "" then return "其他模组" end
  return owner
end

local next_tick = 0
local next_opts = 0
local next_action_check = 0
local next_ready_check = 0
local cached_opts = nil
local cached_world_ready = false
local next_scan = 0
local next_keep_hp = 0
local next_upkeep = 0
local next_popup_dismiss = 0
local next_audit = 0
local global_reconnect_wait = {
  active = false,
  started_at = 0,
  next_poll_at = 0,
  base_success_count = 0,
}

local active_daily = daily_job.new_state()
local DAILY_POLL_GAP = 0.40
local DAILY_REPORT_GAP = 1.0

local last_action_seq = ""
local deferred_action = ""
local last_world = 0

-- 快捷键边沿检测
local key_down_toggle = false
local key_down_once = false
local key_down_hp = false
local unready_since = 0
local last_unready_ui_log = 0

-- 运行时状态
local world = {
  id = 0, loading = false, aoi_paused = false, valid = false,
  x = 0, y = 0, z = 0, uid = 0, cur_ball = 0, cards = {},
  player_lv = 0,
}

-- 各模块共用同一份计时、桥接与扫描状态，启停时只重置对应字段。
local runtime = {
  lua_mgr = nil,
  helper_ready = false,
  elapsed = 0,
  last_report = "",
  last_scan_json = "",
  last_score_recommendation = "",
  last_work_protect_snapshot = "",
  next_protect_snapshot = 0,
  tp_since_cleanup = 0,
  tps_since_reload = 0,
  next_vram_check = 0,
  last_map_reload_at = -9999,
  vram_baseline_mb = 0,
  vram_baseline_ready_at = 0,
  tp_trace = nil,
  logged_empty_scan = false,
  tp_recover_until = 0,
  last_monsters = {},
}

local run = {
  active = false,
  mode = "nearby",
  phase = "idle",      -- idle | travel | landing | settle | work | catch_wait | map_wait | respawn_wait | reload_out | reload_back | revive_out | revive_back
  tp_holding = false,  -- 是否正在探测落点或等待原生传送到位
  reload = nil,        -- 高显存跨图清缓存现场 { origin_world, transit_world, resume_phase, before_mb, source, ... }
  revive = nil,        -- 队伍角色阵亡回主城复活现场 { origin_world, revive_world, same_map, resume_phase, ... }
  boss_diff = nil,     -- 首领巡回切至最高世界等级现场 { origin_world, from_lv, target_lv, stage, ... }
  boss_diff_checked = {}, -- 本次运行已核验/切换过最高世界等级的大世界地图 [world_id] = true
  next_revive_check = 0,
  revive_cooldown_until = 0,
  route = {},
  stop_idx = 0,
  pass_done = 0,
  max_passes = 3,
  stop_until = 0,
  stop_hard_until = 0,
  stop_throws = 0,
  stop_cleared_next_check = 0,
  stop_all_map_ids_zero = false,
  dual_skip_logged = {},
  empty_confirm_since = 0,
  empty_confirm_scans = 0,
  wait_until = 0,
  respawn_base = 0,
  boss_worlds_done = {},  -- [world_id] = true（首领巡回本轮中已清完 0/5 的地图）
  boss_wait_poll_at = 0,
  boss_wait_deadline = 0,
  boss_wait_target_t = 0,
  boss_last_switch_at = 0,
  boss_clear_all = true,
  boss_summary = nil,
  map_round_started = {}, -- [world_id] = elapsed（该地图本轮第 1 站开始时间）
  map_first_stop = {},    -- [world_id] = { x, y, z }（下一轮优先从最早清掉的第 1 站起跑）
  work_refresh_next = 0,  -- 工作奇波下一次查询全图点位刷新状态的时间（elapsed；轮询间隔 WORK_REFRESH_QUERY_GAP）
  current_target = nil,
  target_tries = {},     -- [uuid] = tries
  target_cooldown_until = {}, -- [uuid] = elapsed（nearby 达重试上限后冷却重置）
  press_tries = {},      -- [uuid] = press rounds
  press_zero_streak = {}, -- [uuid] = consecutive zero-hit weaken calls
  press_started = {},    -- [uuid] = first press attempt elapsed
  press_last_hp = {},    -- [uuid] = last observed HP during press
  press_last_progress = {}, -- [uuid] = last elapsed when HP decreased during press
  mythical_exhausted = false, -- 本轮已确认周限幻域兽星结次数用尽
  kill_tries = {},       -- [uuid] = kill rounds
  kill_zero_streak = {}, -- [uuid] = consecutive zero-hit kill calls
  kill_started = {},     -- [uuid] = first kill attempt elapsed
  kill_last_hp = {},     -- [uuid] = last observed HP during kill
  kill_last_progress = {}, -- [uuid] = last elapsed when HP decreased
  uncatchable_wait = {}, -- [uuid] = { since = elapsed, probed = false, probe_accepted = false }
  approach_tries = {},   -- [uuid] = tries（超距目标自动拉近次数）
  approach_target_uuid = nil,
  killed_uuids = {},     -- [uuid] = true
  caught = 0,
  missed = 0,
  killed = 0,
  released = 0,
  work_passed = 0,
  work_missed = 0,
  work_note = "",
  note = "",
  once_mode = false,
  once_unfiltered = false,
  release_mode_snapshot = 0,
  upkeep_drain_until = 0,
}

local config = require("config").init({ planner = planner, world = world, run = run })
-- 停止巡回要调用桥接，队伍复活失败时也要回调 stop_run。
local world_state, call_bridge

-- ---- 启停控制 ----
local function build_grind_options(g, ctx, opts)
  local pet_ids = grind_targets.parse_series_ids(
    opts.kibo_series,
    opts.kibo_series_present == true,
    { opts.kibo_series_1, opts.kibo_series_2, opts.kibo_series_3 }
  )
  local raw_elems = opts.kibo_elements_raw ~= nil and tostring(opts.kibo_elements_raw) or nil
  local elements, any_elem = grind_targets.parse_elements_map(raw_elems, opts.kibo_elems)
  local card_opts = {
    special_card_priority = opts.special_card_priority,
    special_ball = opts.special_ball,
    custom_shiny_species = opts.custom_shiny_species,
    custom_shiny_card_priority = opts.custom_shiny_card_priority,
    shiny_prismatic = opts.shiny_prismatic,
    fallback_hand_card = opts.fallback_hand_card,
    cur_ball = world.cur_ball or 0,
  }
  local function respawn_now()
    return (ctx and type(ctx.now) == "function") and (tonumber(ctx.now()) or 0) or 0
  end
  local function respawn_read(name)
    if ctx and type(ctx.read_state) == "function" then
      local ok, raw = pcall(ctx.read_state, name)
      if ok and type(raw) == "string" and raw ~= "" then return raw end
    end
    if runtime.helper_ready and g then
      local raw = call_bridge(g, string.format("read_state_file(%q)", name))
      if type(raw) == "string" and raw ~= RELOAD_SENTINEL and raw ~= "" then return raw end
    end
    return ""
  end
  local function respawn_write(name, content)
    if ctx and type(ctx.write_state) == "function" then
      return ctx.write_state(name, content)
    end
    return false
  end
  grind_respawn.load(grind_respawn_store, respawn_read, respawn_now())
  local respawn_api = {
    now = respawn_now,
    get_due = function(map_id, pid)
      return grind_respawn.get_due(grind_respawn_store, world.uid, map_id, pid, respawn_now())
    end,
    on_kill = function(map_id, pid, server_due)
      local now = respawn_now()
      if server_due and server_due > now then
        grind_respawn.record(grind_respawn_store, world.uid, map_id, pid, server_due, "srv", now)
      elseif now > 0 then
        grind_respawn.record(grind_respawn_store, world.uid, map_id, pid, now + grind_respawn.DEFAULT_KILL_CD, "kill", now)
      end
    end,
    on_server_due = function(map_id, pid, server_due)
      local now = respawn_now()
      if server_due and server_due > now then
        grind_respawn.record(grind_respawn_store, world.uid, map_id, pid, server_due, "srv", now)
      end
    end,
    on_empty = function(map_id, pid)
      local now = respawn_now()
      if now > 0 then
        grind_respawn.record(grind_respawn_store, world.uid, map_id, pid, now + grind_respawn.EMPTY_CONFIRM_CD, "empty", now)
      end
    end,
    on_alive = function(map_id, pid)
      grind_respawn.clear(grind_respawn_store, world.uid, map_id, pid)
    end,
    flush = function(force)
      return grind_respawn.flush(grind_respawn_store, respawn_write, respawn_now(), force == true)
    end,
  }
  return {
    pet_ids = pet_ids,
    elements = elements,
    any_elem = any_elem,
    hybrid = opts.kibo_hybrid_fallback == true or nil,
    keep_flash = opts.kibo_keep_flash ~= false,
    max_diff_on_special = opts.kibo_max_diff_on_special == true,
    dual_map = opts.dual_map == true,
    respawn = respawn_api,
    can_switch_world = function(target_map_id)
      if planner and planner.has_grind_targets then
        return planner.has_grind_targets(target_map_id, pet_ids, elements, any_elem)
      end
      return true
    end,
    transfer_world = function(target_map_id)
      return call_bridge(g, string.format("transfer_map(%d)", tonumber(target_map_id) or 0))
    end,
    kill_boss = opts.kibo_kill_boss ~= false,
    mute = opts.kibo_mute ~= false,
    card_opts = card_opts,
    on_caught = function(lc, cur)
      run.caught = (run.caught or 0) + 1
      local eid_str = tostring(lc.entity_id or (cur and cur.id) or "")
      local label = grind_targets.kibo_special_label(lc.special_type)
      local disp_name = lc.name or "特殊奇波"
      local cname = config.card_names[tonumber(lc.card_id) or 0]
      local card_txt = cname and (cname .. "星结卡") or "星结卡"
      results.event(nil, "caught", eid_str, disp_name, lc.card_id, nil, label)
      results.event(nil, "event", "", "", nil, nil, string.format("%s已星结（%s）", disp_name, card_txt))
      if ctx then results.flush(ctx) end
    end,
    on_custom_shiny_no_card = function(info)
      local cur_opts = cached_opts or opts
      local custom_order = planner.parse_card_priority(cur_opts and cur_opts.custom_shiny_card_priority or "")
      local card_labels = {}
      for _, cid in ipairs(custom_order) do
        local cname = config.card_names[cid]
        card_labels[#card_labels + 1] = cname and (cname .. "星结卡") or ("#" .. tostring(cid))
      end
      local cards_text = table.concat(card_labels, " / ")
      local pet_name = tostring(info and info.pet_name or "奇波")
      local map_id = tonumber(info and info.map_id) or world.id
      results.emit_shiny_card_alert(ctx, {
        clock = math.floor(runtime.elapsed or 0),
        pet_id = info and info.pet_id or 0,
        pet_name = pet_name,
        cards_label = cards_text,
        mode = "grind",
        map_name = config.world_display_name(map_id),
      })
      results.event(nil, "event", "", pet_name, nil, nil,
        cards_text ~= "" and ("纯闪光暂无指定星结卡（" .. cards_text .. "），已就地停手") or "纯闪光暂无指定星结卡，已就地停手")
      if ctx then results.flush(ctx) end
    end,
    on_need_card = function()
      local cur_opts = cached_opts or opts
      if not cur_opts or not cur_opts.auto_craft then return end
      if (runtime.elapsed - last_grind_craft_at) < 8.0 then return end
      last_grind_craft_at = runtime.elapsed
      local order = planner.effective_card_order(cur_opts.special_card_priority, cur_opts.special_ball, true)
      local cid = 0
      for _, id in ipairs(order) do
        if id ~= 1000091 then cid = id; break end
      end
      if cid > 0 and runtime.helper_ready then
        local res = call_bridge(g, string.format("craft_card(%d,%d)", cid, cur_opts.craft_target))
        if ctx and ctx.log and type(res) == "string" and res:match("^made:") then
          ctx.log("一键刷怪 · 触发自动制卡补给 卡=" .. (config.card_names[cid] or tostring(cid)) .. " 结果=" .. res)
        end
      end
    end,
  }
end

local function ensure_grind_scene(g)
  if not g then return nil end
  if not grind_scene then
    local ok, sc = pcall(grind_world.new, g)
    if not ok or not sc then return nil end
    grind_scene = sc
  end
  local ok_id, mid = pcall(grind_world.map_id, grind_scene)
  if not ok_id or not mid or mid <= 0 then return nil end
  if grind_scene.map_id and grind_scene.map_id ~= mid then
    if kibo_hk and grind_mods.kibo_hotkey then
      pcall(grind_mods.kibo_hotkey.reset, kibo_hk, grind_scene)
    end
    local ok_new, sc = pcall(grind_world.new, g)
    if not ok_new or not sc then grind_scene = nil; return nil end
    grind_scene = sc
  end
  grind_scene.map_id = mid
  grind_scene.frame = grind_frame
  local ok_mode, m = pcall(grind_world.mode, grind_scene)
  if ok_mode and m then grind_scene.mode = m end
  return grind_scene
end

local function stop_run(g, reason, keep_one_hp, ctx)
  local was_active = run.active
  local was_grind = grind_state.running or (run.active and run.mode == "grind")
  if run.active then
    results.set_killed(was_grind and (grind_state.killed or 0) or (run.killed or 0))
    local completed = reason and (
      reason:find("^已完成")
      or reason:find("^已达捕捉上限")
      or reason:find("^目标首领今日")
      or reason:find("^大世界奇波图鉴已全部补满")
      or (run.once_mode and reason:find("^星结成功"))
    )
    results.finish(completed and "completed" or "stopped", reason)
    if ctx and ctx.log then
      ctx.log(string.format("巡回传送诊断 · 停止 模式=%s 阶段=%s 已完成轮次=%d/%d 已抓=%d 已杀=%d 原因=%s",
        tostring(run.mode), tostring(run.phase), run.pass_done or 0, run.max_passes or 0,
        run.caught or 0, was_grind and (grind_state.killed or 0) or (run.killed or 0),
        tostring(reason or "")))
    end
  end
  if grind_state.running and grind_mods.auto_kibo then
    pcall(grind_mods.auto_kibo.stop, grind_state, reason or "一键刷怪已停止", grind_scene)
  elseif was_grind and grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.finish, grind_state, grind_scene)
  end
  if run.tp_holding then
    pcall(call_bridge, g, "tp_cancel()")
    run.tp_holding = false
  end
  if run.active and not was_grind then
    pcall(call_bridge, g, "catch_stop()")
    if not keep_one_hp then
      pcall(call_bridge, g, "clear_hp_locks()")
    end
  end
  if was_active or was_grind then
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
  end
  -- 若停跑瞬间仍有刚抓获待核对评分或等待离库的奇波，开启短时排空窗口按本轮快照放生策略结算完，不丢单
  if was_active and not was_grind and runtime.helper_ready and (run.release_mode_snapshot > 0 or (run.result_job_spec and run.result_job_spec ~= "") or (run.result_job or 0) > 0) then
    local pending = tonumber(call_bridge(g, "upkeep_pending_count()")) or 0
    if pending > 0 then
      run.upkeep_drain_until = runtime.elapsed + UPKEEP_DRAIN_SEC
    else
      run.upkeep_drain_until = 0
    end
  else
    run.upkeep_drain_until = 0
  end
  run.active = false
  run.once_mode = false
  run.once_unfiltered = false
  run.phase = "idle"
  run.reload = nil
  run.revive = nil
  run.next_revive_check = 0
  run.revive_cooldown_until = 0
  run.map_wait_target = 0
  run.map_wait_arrived = 0
  run.map_wait_deadline = 0
  run.route = {}
  run.stop_idx = 0
  run.stop_hard_until = 0
  run.stop_throws = 0
  run.stop_cleared_next_check = 0
  run.stop_all_map_ids_zero = false
  run.dual_skip_logged = {}
  run.empty_confirm_since = 0
  run.empty_confirm_scans = 0
  run.respawn_base = 0
  run.boss_filler_active = false
  run.filler_poll_at = 0
  run.map_round_started = {}
  run.map_first_stop = {}
  run.work_refresh_next = 0
  run.target_cooldown_until = {}
  run.press_tries = {}
  run.press_zero_streak = {}
  run.press_started = {}
  run.press_last_hp = {}
  run.press_last_progress = {}
  run.kill_tries = {}
  run.kill_zero_streak = {}
  run.kill_started = {}
  run.kill_last_hp = {}
  run.kill_last_progress = {}
  run.boss_last_switch_at = 0
  run.boss_diff = nil
  run.boss_diff_checked = {}
  pcall(call_bridge, g, "world_diff_clear()")
  run.uncatchable_wait = {}
  run.approach_tries = {}
  run.approach_target_uuid = nil
  run.current_target = nil
  runtime.tp_recover_until = 0
  if reason and reason ~= "" then
    run.note = reason
  end
  if was_active and not was_grind and runtime.tp_since_cleanup >= 3 then
    world_state.maybe_cleanup_assets(g, ctx, true)
  end
end

world_state = require("world_state").init({
  run = run, world = world, runtime = runtime,
  planner = planner, results = results, config = config,
  BRIDGE_SRC = BRIDGE_SRC, RELOAD_SENTINEL = RELOAD_SENTINEL,
  CLEANUP_EVERY_TPS = CLEANUP_EVERY_TPS,
  stop_run = stop_run,
  -- 配置、刷怪状态和热键实例会在运行中替换，汇报时读取当前值。
  get_status_inputs = function() return kibo_hk, grind_state, cached_opts end,
})
call_bridge = world_state.call_bridge
local report = world_state.report
local status_summary = world_state.status_summary

-- ---- 每日任务联动 ----
local function effective_ctx(ctx)
  if active_daily.id ~= "" and type(active_daily.overrides) == "table" then
    return daily_job.wrap_ctx(ctx, active_daily.overrides)
  end
  return ctx
end

local function daily_finish(ctx, state_name, summary, err_msg)
  if active_daily.id == "" then return end
  local jid = active_daily.id
  daily_job.write_result(active_daily, ctx, jid, state_name, "", "", summary or "", err_msg or "")
  active_daily.id = ""
  active_daily.overrides = nil
  active_daily.started = false
  active_daily.mode = ""
  deferred_action = ""
  cached_opts = nil
  next_opts = 0
end

local function sync_daily_progress(ctx)
  if active_daily.id == "" then return end
  if run.active then
    active_daily.started = true
    if runtime.elapsed >= active_daily.next_report_at then
      active_daily.next_report_at = runtime.elapsed + DAILY_REPORT_GAP
      local sum = status_summary()
      local phase = (world.id and world.id > 0) and ("world_" .. tostring(world.id)) or (run.phase or "running")
      daily_job.write_result(active_daily, ctx, active_daily.id, "running", phase, sum, sum, "")
    end
  elseif active_daily.started then
    local note = tostring(run.note or "")
    local sum = ""
    if active_daily.mode == "grind" then
      sum = string.format("击杀 %d · 抓捕 %d · 保留 %d",
        grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0)
    else
      sum = string.format("抓捕 %d 只 · 放生 %d 只", run.caught or 0, run.released or 0)
    end
    if note ~= "" then sum = note .. " · " .. sum end
    if note:find("手动停止", 1, true) or note:find("快捷键已停止", 1, true) then
      daily_finish(ctx, "stopped", sum, "")
    elseif note:find("被拦截", 1, true) or note:find("接管", 1, true) or note:find("异常", 1, true) or note:find("超时", 1, true) then
      daily_finish(ctx, "error", sum, note)
    else
      daily_finish(ctx, "done", sum, "")
    end
  end
end

-- 当前地图启动巡回时若 0 个匹配点位，自动寻找有匹配点位的大世界（100 新芽山谷 / 101 弗利斯城邦）。
local function pick_target_world_for_empty_route(mode, cur_wid, opts, dex_incomplete_raw)
  if mode ~= "work" and mode ~= "dex" and mode ~= "route" and mode ~= "boss" and mode ~= "tour" then
    return nil
  end
  local candidates
  if cur_wid == 100 then
    candidates = { 101 }
  elseif cur_wid == 101 then
    candidates = { 100 }
  else
    candidates = { 100, 101 }
  end
  for _, wid in ipairs(candidates) do
    local probe = {}
    for k, v in pairs(opts) do probe[k] = v end
    probe.work_player_lv = world.player_lv or 0
    local route = planner.build_route(wid, mode, 0, 0, 0, probe, "", dex_incomplete_raw)
    if #route > 0 then
      return wid, #route
    end
  end
  return nil
end

local function start_run(g, opts, once_mode, force_boss_clear, force_grind, ctx)
  stop_run(g, "", opts.keep_one_hp, ctx)
  if not world.valid then
    run.note = "角色未进入大世界"
    return false
  end
  local lock_res = call_bridge(g, 'lock_acquire("kogyoku.capture")')
  if lock_res ~= "ok" then
    local busy_owner = type(lock_res) == "string" and lock_res:match("^busy:(.+)$") or ""
    run.note = string.format("启动被拦截：%s正在运行，请先停止后再试", format_lock_owner_name(busy_owner))
    if ctx and ctx.log then ctx.log("互斥锁 · " .. run.note) end
    return false
  end
  local mode = once_mode and "nearby" or (force_grind and "grind" or (force_boss_clear and "boss" or opts.mode))
  if mode == "tour" and not (opts.tour_special or opts.tour_boss or opts.tour_mythical or opts.tour_dex or opts.tour_species) then
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
    run.note = "请先在顶部勾选至少一项巡回目标（特殊奇波 / 珍稀首领 / 幻兽 / 补图鉴 / 指定奇波）"
    return false
  end
  if mode == "grind" then
    if not ensure_grind_modules(ctx) then
      pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
      run.note = "一键刷怪模块加载中或失败，请稍后重试"
      return false
    end
    local sc = ensure_grind_scene(g)
    if not sc then
      pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
      run.note = "大世界场景尚未就绪，请进入大世界后重试"
      return false
    end
    run.result_job = 0
    run.result_jobs = {}
    run.result_job_spec = ""
    run.result_thresholds = {}
    run.result_threshold_spec = ""
    run.result_threshold = 0
    local id = results.start(call_bridge(g, "result_clock()"), "grind", {}, 0, nil)
    call_bridge(g, string.format("upkeep_reset(%q)", id))
    run.active = true
    run.once_mode = false
    run.mode = "grind"
    run.phase = "grind"
    run.route = {}
    run.stop_idx = 0
    run.pass_done = 0
    run.caught = 0
    run.missed = 0
    run.killed = 0
    run.released = 0
    run.note = ""
    run.grind_started_at = runtime.elapsed
    run.grind_stop_mode = opts.kibo_stop_mode or "loop"
    run.grind_stop_sec = math.max(60, (tonumber(opts.kibo_stop_minutes) or 20) * 60)
    run.grind_saw_activity = false
    grind_lock_check_at = runtime.elapsed + 1.0
    local gopts = build_grind_options(g, ctx, opts)
    gopts.once = run.grind_stop_mode == "once"
    local ok_start, err_start = pcall(grind_mods.auto_kibo.start, grind_state, gopts, sc)
    if not ok_start then
      pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
      run.active = false
      run.phase = "idle"
      run.note = "一键刷怪启动失败：" .. tostring(err_start)
      results.finish("stopped", run.note)
      if ctx and ctx.log then ctx.log("一键刷怪 · " .. run.note) end
      return false
    end
    if ctx then results.flush(ctx) end
    return true
  end
  local thresholds = (mode == "work") and planner.resolve_work_thresholds(
    opts.work_jobs or opts.work_job, world.player_lv or 0,
    opts.work_score_mode, opts.work_job_scores, opts.work_min_score) or {}
  local threshold_spec = (mode == "work") and planner.format_work_thresholds(opts.work_jobs or opts.work_job, thresholds) or ""
  local first_threshold = (mode == "work") and (thresholds[opts.work_job] or opts.work_min_score) or 0
  local rel_mode = world_state.effective_release_mode(mode, opts)
  run.result_job = mode == "work" and opts.work_job or 0
  run.result_jobs = mode == "work" and (opts.work_jobs or { opts.work_job }) or {}
  run.result_job_spec = mode == "work" and (opts.work_job_spec or tostring(opts.work_job)) or ""
  run.result_thresholds = thresholds
  run.result_threshold_spec = threshold_spec
  run.result_threshold = first_threshold
  run.result_other_work_mode = (mode == "work") and opts.protect_other_work_mode or "auto"
  run.result_other_work_threshold = opts.protect_other_work_score > 0 and opts.protect_other_work_score or first_threshold
  world_state.sync_upkeep_job_policy(mode, opts, rel_mode)
  run.release_mode_snapshot = rel_mode
  run.upkeep_drain_until = 0
  local boss_clear_mode = world_state.is_boss_clear_tour(mode, opts)
  local dex_only_mode = world_state.is_dex_only_tour(mode, opts)
  local result_mode = boss_clear_mode and "boss" or (dex_only_mode and "dex" or mode)
  local id = results.start(call_bridge(g, "result_clock()"), result_mode,
    run.result_jobs, first_threshold, mode == "work" and thresholds or nil)
  call_bridge(g, string.format("upkeep_reset(%q)", id))
  run.active = true
  run.once_mode = once_mode == true
  run.once_unfiltered = (once_mode == true) and (opts.mode ~= "nearby" and opts.mode ~= "route")
  run.mode = mode
  run.pass_done = 0
  run.max_passes = opts.max_passes
  run.force_boss_clear = force_boss_clear == true
  run.boss_clear_all = boss_clear_mode and (run.force_boss_clear or opts.boss_clear_all ~= false)
  run.boss_worlds_done = {}
  run.boss_wait_poll_at = 0
  run.boss_wait_deadline = 0
  run.boss_wait_target_t = 0
  run.boss_last_switch_at = 0
  run.boss_summary = nil
  run.boss_diff = nil
  run.boss_diff_checked = {}
  run.target_tries = {}
  run.target_cooldown_until = {}
  run.work_refresh_next = 0
  run.press_tries = {}
  run.press_zero_streak = {}
  run.press_started = {}
  run.press_last_hp = {}
  run.press_last_progress = {}
  run.mythical_exhausted = world_state.is_mythical_spent_this_week(g)
  run.kill_tries = {}
  run.kill_zero_streak = {}
  run.kill_started = {}
  run.kill_last_hp = {}
  run.kill_last_progress = {}
  run.uncatchable_wait = {}
  run.approach_tries = {}
  run.approach_target_uuid = nil
  run.killed_uuids = {}
  run.empty_confirm_since = 0
  run.empty_confirm_scans = 0
  run.stop_cleared_next_check = 0
  run.stop_all_map_ids_zero = false
  run.dual_skip_logged = {}
  run.caught = 0
  run.missed = 0
  run.killed = 0
  run.released = 0
  run.work_passed = 0
  run.work_missed = 0
  run.work_note = ""
  run.note = ""
  run.reload = nil
  run.revive = nil
  run.next_revive_check = 0
  run.revive_cooldown_until = 0
  run.map_wait_target = 0
  run.map_wait_arrived = 0
  run.map_wait_deadline = 0
  runtime.tps_since_reload = 0
  runtime.next_vram_check = runtime.elapsed + VRAM_CHECK_GAP
  runtime.vram_baseline_mb = 0
  runtime.vram_baseline_ready_at = runtime.elapsed + 6.0

  if run.once_mode or run.mode == "nearby" then
    run.route = {}
    run.stop_idx = 0
    run.phase = "work"
    run.stop_until = runtime.elapsed + 999999
    return true
  end

  local live_boss = call_bridge(g, "boss_live_points()") or ""
  local need_dex = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
  local dex_incomplete = need_dex and world_state.query_dex_incomplete(g) or ""
  local has_dex_data = false
  if need_dex then
    local _
    local dex_cnt = 0
    has_dex_data, _, dex_cnt = planner.parse_dex_incomplete(dex_incomplete)
    if has_dex_data and ctx and ctx.log then
      ctx.log(string.format("补图鉴规划 · 当前未满图鉴物种=%d 地图=%d", dex_cnt, world.id))
    end
  end
  opts.work_player_lv = world.player_lv or 0
  run.route = planner.build_route(world.id, run.mode, world.x, world.y, world.z, opts, live_boss, dex_incomplete)
  if #run.route == 0 then
    if world_state.is_boss_clear_tour(run.mode, opts) then
      local summary = planner.boss_route_summary(world.id, opts, live_boss)
      run.boss_summary = summary
      if summary.cooling_count > 0 then
        -- 双图轮替开启时，本图全在冷却先切另一张未清完的地图清活首领
        if opts.dual_map and (world.id == 100 or world.id == 101) then
          local next_city = (world.id == 100) and 101 or 100
          if not run.boss_worlds_done[next_city] and #planner.build_route(next_city, run.mode, 0, 0, 0, opts, "") > 0 then
            local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
            if tr == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = next_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = runtime.elapsed + 45.0
              run.wait_until = runtime.elapsed + 2.0
              run.boss_last_switch_at = runtime.elapsed
              run.note = string.format("%s目标首领均在冷却，先切换至%s…",
                config.world_display_name(world.id), config.world_display_name(next_city))
              return true
            end
          end
        end
        local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
        run.phase = "respawn_wait"
        run.boss_wait_target_t = runtime.elapsed + cd
        run.boss_wait_poll_at = runtime.elapsed + 5.0
        run.boss_wait_deadline = runtime.elapsed + math.max(95, cd + 40)
        run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
          world_state.format_countdown(cd), summary.total_bosses_left, summary.total_remain)
        return true
      end
      run.boss_worlds_done[world.id] = true
    end
    local next_city = pick_target_world_for_empty_route(run.mode, world.id, opts, dex_incomplete)
    if next_city and run.boss_worlds_done[next_city] then next_city = nil end
    local transfer_err = ""
    if next_city then
      local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
      if tr == "ok" then
        run.phase = "map_wait"
        run.map_wait_target = next_city
        run.map_wait_arrived = 0
        run.map_wait_deadline = runtime.elapsed + 45.0
        run.wait_until = runtime.elapsed + 2.0
        run.note = string.format("%s没有符合条件的点位，正在自动传送至%s…",
          config.world_display_name(world.id), config.world_display_name(next_city))
        return true
      end
      transfer_err = string.format("（自动跨图失败：%s）", tostring(tr or "nil"))
    end
    run.active = false
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
    if world_state.is_dex_only_tour(run.mode, opts) and has_dex_data then
      run.note = "大世界奇波图鉴已全部补满（无需巡回）" .. transfer_err
      results.finish("completed", run.note)
    elseif world_state.is_boss_clear_tour(run.mode, opts) and run.boss_summary and run.boss_summary.has_live_data and run.boss_summary.total_bosses_left == 0 then
      run.note = string.format("目标首领今日挑战次数已全部清完（%s）%s", config.world_display_name(world.id), transfer_err)
      results.finish("completed", run.note)
    else
      run.note = config.format_no_route_note(opts, false) .. transfer_err
      results.finish("stopped", run.note)
    end
    return false
  end
  if run.mode == "work" then
    local all_route_init = run.route
    local all_count = #all_route_init
    local ready = world_state.query_work_ready(g, world.id, all_route_init)
    local ready_route = planner.filter_work_route(all_route_init, ready)
    if #ready_route == 0 then
      run.phase = "respawn_wait"
      run.work_refresh_next = runtime.elapsed + WORK_REFRESH_QUERY_GAP
      run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", all_count, WORK_REFRESH_QUERY_GAP)
      if ctx and ctx.log then
        ctx.log(string.format("工作奇波刷新查询 · 地图=%d 当前无已刷新点位（0/%d），进入等待查询", world.id, all_count))
      end
      return true
    end
    local boss_only_filler = (active_daily.id == "") and world_state.route_has_non_boss(all_route_init) and (not world_state.route_has_non_boss(ready_route))
    run.boss_filler_active = boss_only_filler
    run.route = ready_route
    if ctx and ctx.log then
      if boss_only_filler then
        ctx.log(string.format("工作奇波轮间插空 · 地图=%d 当前仅首领已刷新（%d/%d），先顺手抓捕（不计入轮数）",
          world.id, #ready_route, all_count))
      else
        ctx.log(string.format("工作奇波刷新查询 · 地图=%d 已刷新 %d/%d 个点位，开始第 1/%d 轮",
          world.id, #ready_route, all_count, math.max(1, run.max_passes or 1)))
      end
    end
  end
  run.stop_idx = 1
  run.phase = "travel"
  if not run.boss_filler_active then
    world_state.begin_map_round(world.id, run.route)
  else
    run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #run.route)
  end
  return true
end

local function tp_to_special(g, ctx)
  world_state.refresh_scan(g, ctx, true)
  local target = nil
  for _, m in ipairs(runtime.last_monsters) do
    if m.special > 0 then target = m; break end
  end
  if not target then
    for _, m in ipairs(runtime.last_monsters) do
      local mythical_spent = m.is_boss and planner.is_mythical_boss(m.pet_id) and m.mythical_catch_avail == false
      if not m.in_dex and m.table_catchable ~= false and not mythical_spent then target = m; break end
    end
  end
  if not target then
    run.note = string.format("已扫描附近 %d 只：暂无特殊或未图鉴奇波", #runtime.last_monsters)
    return
  end
  local res = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,8.0)", target.x, target.y, target.z))
  if res == "ok" then
    run.tp_holding = true
    local tag = target.special > 0 and planner.special_label(target.special) or "未图鉴"
    run.note = string.format("正在安全传送至 %s·%s（%.0fm）", tag, target.name, target.dist or 0)
  else
    run.note = "传送失败: " .. tostring(res)
  end
end

local function craft_card_now(g, ctx, opts)
  local normal_order = planner.effective_card_order(opts.normal_card_priority, opts.normal_ball, false)
  local craft_id = normal_order[1] or 0
  if craft_id <= 0 then
    run.note = "未配置普通目标星结卡优先级"
    return
  end
  local card_label = config.card_names[craft_id] and (config.card_names[craft_id] .. "卡") or ("卡" .. tostring(craft_id))
  local target = math.max(10, tonumber(opts.craft_target) or 50)
  local res = tostring(call_bridge(g, string.format("craft_card(%d,%d)", craft_id, target)) or "")
  local made = res:match("^made:(%d+)$")
  if made then
    run.note = string.format("已发起快捷制卡：%s +%s 张（目标 %d 张）", card_label, made, target)
  elseif res == "enough" then
    run.note = string.format("%s库存已满 %d 张，无需补充", card_label, target)
  elseif res == "locked" then
    run.note = string.format("%s快捷配方未解锁", card_label)
  elseif res == "busy" then
    run.note = "快捷生产队列已满，稍后再试"
  elseif res == "no_mat" then
    run.note = string.format("%s制卡材料不足", card_label)
  elseif res == "cool" then
    run.note = "快捷制卡冷却中，请稍候"
  else
    run.note = "快捷制卡失败: " .. (res ~= "" and res or "未知错误")
  end
  ctx.log("手动制卡 · " .. run.note)
end

local function cleanup_cache_now(g, ctx)
  local res = tostring(call_bridge(g, "cleanup_assets(true)") or "")
  local mem = world_state.read_memory_stats(g)
  local mem_tag = (mem and mem.gfx_mb > 0) and string.format("（当前%s %.1fGB）", world_state.format_mem_source(mem.source), mem.gfx_mb / 1024.0) or ""
  if res == "started" then
    runtime.tp_since_cleanup = 0
    run.note = "已触发资源与显存清理" .. mem_tag
  elseif res == "running" then
    run.note = "资源清理正在进行中" .. mem_tag
  elseif res == "busy" then
    run.note = "当前正在传送或星结，暂不清理"
  else
    run.note = "资源清理不可用: " .. (res ~= "" and res or "未知")
  end
  ctx.log("手动清缓存 · " .. run.note)
end

local function maybe_start_vram_reload(g, ctx, opts, resume_phase, force_check)
  if not run.active or run.once_mode or run.mode == "nearby" or run.reload ~= nil then return false end
  if not opts.auto_map_reload_vram then return false end
  if world.id ~= 100 and world.id ~= 101 then return false end
  if not force_check and runtime.elapsed < runtime.next_vram_check then return false end
  runtime.next_vram_check = runtime.elapsed + VRAM_CHECK_GAP

  local mem = world_state.read_memory_stats(g)
  if not mem or mem.gfx_mb <= 0 then return false end
  if runtime.vram_baseline_mb <= 0 and runtime.elapsed >= runtime.vram_baseline_ready_at then
    runtime.vram_baseline_mb = mem.gfx_mb
  end
  if runtime.tps_since_reload < VRAM_RELOAD_MIN_TPS then return false end
  if (runtime.elapsed - runtime.last_map_reload_at) < VRAM_RELOAD_COOLDOWN then return false end

  local thresh_mb, is_manual = world_state.resolve_vram_threshold_mb(mem, opts)
  if mem.gfx_mb < thresh_mb then return false end
  -- 自动模式下要求较基线至少增长 512MB，避免高画质常驻占满时无意义反复切图
  if not is_manual and runtime.vram_baseline_mb > 0 and (mem.gfx_mb - runtime.vram_baseline_mb) < VRAM_RELOAD_MIN_GROWTH_MB then
    return false
  end

  local transit = tonumber(call_bridge(g, string.format("pick_reload_city(%d)", world.id))) or 0
  if transit <= 0 or transit == world.id then return false end

  pcall(call_bridge, g, "clear_hp_locks()")
  local res = call_bridge(g, string.format("transfer_map(%d)", transit))
  if res ~= "ok" then
    runtime.last_map_reload_at = runtime.elapsed - VRAM_RELOAD_COOLDOWN + 120.0
    ctx.log(string.format("显存自动回收 · 跨图发起失败 目标地图=%d 原因=%s（2 分钟后重试）", transit, tostring(res)))
    return false
  end

  local label = world_state.format_mem_source(mem.source)
  run.reload = {
    origin_world = world.id,
    transit_world = transit,
    resume_phase = resume_phase or "travel",
    before_mb = mem.gfx_mb,
    threshold_mb = thresh_mb,
    source = mem.source,
    started = runtime.elapsed,
    deadline = runtime.elapsed + VRAM_RELOAD_OUT_TIMEOUT,
    arrived_at = 0,
    retried_back = false,
  }
  run.phase = "reload_out"
  run.note = string.format("%s较高(%.1fGB)，正在切往%s清理缓存…", label, mem.gfx_mb / 1024.0, config.world_display_name(transit))
  ctx.log(string.format("显存自动回收 · 触发跨图清缓存 %s=%.0fMB >= 阈值%.0fMB（基线%.0fMB 引擎保留%.0fMB） %s(%d)→%s(%d) 暂存进度=第%d轮 站点%d/%d",
    label, mem.gfx_mb, thresh_mb, runtime.vram_baseline_mb, mem.unity_res_mb,
    config.world_display_name(world.id), world.id, config.world_display_name(transit), transit,
    run.pass_done + 1, math.max(1, run.stop_idx), #run.route))
  return true
end

local tour_runner = require("tour_runner").init({
  run = run, world = world, runtime = runtime, active_daily = active_daily,
  planner = planner, results = results, config = config, world_state = world_state,
  stop_run = stop_run, maybe_start_vram_reload = maybe_start_vram_reload,
  WORK_REFRESH_QUERY_GAP = WORK_REFRESH_QUERY_GAP,
  CLEANUP_EVERY_TPS = CLEANUP_EVERY_TPS,
  VRAM_CHECK_GAP = VRAM_CHECK_GAP,
  VRAM_RELOAD_COOLDOWN = VRAM_RELOAD_COOLDOWN,
  CATCH_APPROACH_MAX_TRIES = CATCH_APPROACH_MAX_TRIES,
})

local ok_bm, build_meta = pcall(require, "build_meta")
local BUILD_VERSION = (ok_bm and type(build_meta) == "table" and type(build_meta.full) == "string" and build_meta.full ~= "")
  and build_meta.full or "0.2.20+dev"

-- ---- 生命周期 ----
function mod.on_start(ctx)
  runtime.lua_mgr = nil
  runtime.helper_ready = false
  runtime.elapsed = 0
  next_tick = 0
  next_opts = 0
  next_action_check = 0
  next_ready_check = 0
  cached_opts = nil
  cached_world_ready = false
  next_scan = 0
  next_keep_hp = 0
  next_upkeep = 0
  next_audit = 0
  -- 记录启动时的旧 revision，防止重开游戏或重新启用时误触发历史残留按钮动作
  deferred_action = ""
  last_action_seq = config.cfg_str(ctx, "revision", "") .. ":" .. config.cfg_str(ctx, "action", "")
  runtime.last_report = ""
  runtime.last_scan_json = ""
  runtime.last_score_recommendation = ""
  runtime.last_work_protect_snapshot = ""
  runtime.next_protect_snapshot = 0
  last_world = 0
  runtime.tp_since_cleanup = 0
  runtime.tps_since_reload = 0
  runtime.next_vram_check = 0
  runtime.last_map_reload_at = -9999
  runtime.vram_baseline_mb = 0
  runtime.vram_baseline_ready_at = 0
  runtime.logged_empty_scan = false
  world.player_lv = 0
  world.aoi_paused = false
  unready_since = 0
  runtime.tp_recover_until = 0
  key_down_toggle = false
  key_down_once = false
  key_down_hp = false
  run.active = false
  run.once_mode = false
  run.once_unfiltered = false
  run.release_mode_snapshot = 0
  run.upkeep_drain_until = 0
  run.empty_confirm_since = 0
  run.empty_confirm_scans = 0
  run.target_cooldown_until = {}
  run.phase = "idle"
  run.reload = nil
  run.revive = nil
  run.next_revive_check = 0
  run.revive_cooldown_until = 0
  runtime.tp_trace = nil
  grind_scene = nil
  grind_frame = { g = ctx and ctx.game, expired = grind_frame_expired }
  grind_state = { running = false }
  kibo_hk = nil
  last_grind_craft_at = -999
  grind_lock_check_at = 0
  if ensure_grind_modules(ctx) and grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.recover, grind_state, config.cfg_str(ctx, "action", ""))
  end
  ctx.log("插件版本：kogyoku.capture " .. BUILD_VERSION)
  ctx.log("巡回原生传送已启用")
  ctx.log("巡回扩展落点搜索已启用")
  ctx.log("逐只评分、放生与星结卡日志已启用")
  ctx.log("评分放生：按星结回包与仓库入库ID核对")
  ctx.log("一键刷怪与大世界 Alt+右键 快捷击杀已集成")
  report(ctx, "waiting_world", "等待进入大世界…")
  return true
end

local function tick_grind_and_hotkey(g, ctx, opts, frame_dt)
  local loading, flow = grind_world.game_loading(g)
  if loading then
    if grind_scene and grind_scene.own_transfer then
      local ok_c, cancelled = pcall(grind_world.cancel_stalled_transfer, grind_scene, flow, frame_dt)
      if not ok_c then
        grind_scene.own_transfer = nil
        ctx.log("一键刷怪 · 无法核实传送状态，停止自动处理 · " .. tostring(cancelled))
      elseif cancelled then
        ctx.log("一键刷怪 · 同地图传送停滞超过 60 秒，已请求中断")
      end
    end
    if (grind_state.audio_retry or grind_state.exit_check) and grind_mods.kibo_session then
      pcall(grind_mods.kibo_session.poll, grind_state, ctx, nil, frame_dt, false)
    end
    if run.active and run.mode == "grind" then
      report(ctx, "loading", "一键刷怪 · 等待游戏加载完成")
      return true
    end
    return false
  end
  if grind_scene and loading == false then
    grind_scene.own_transfer = nil
  end

  local need_grind_env = grind_state.running
    or (kibo_hk and kibo_hk.active)
    or opts.kibo_alt_kill
    or grind_state.audio_retry
    or grind_state.exit_check
    or grind_state.exit_watch
  if not need_grind_env then return false end

  if not ensure_grind_modules(ctx) then return false end
  local sc = ensure_grind_scene(g)

  if grind_state.running and grind_state.options then
    grind_state.options.max_diff_on_special = opts.kibo_max_diff_on_special == true
    grind_state.options.dual_map = opts.dual_map == true
    local mute = opts.kibo_mute ~= false
    if mute ~= grind_state.options.mute and grind_mods.kibo_session then
      pcall(grind_mods.kibo_session.set_mute, grind_state, sc, mute)
    end
    if grind_state.options.card_opts then
      grind_state.options.card_opts.special_card_priority = opts.special_card_priority
      grind_state.options.card_opts.special_ball = opts.special_ball
      grind_state.options.card_opts.custom_shiny_species = opts.custom_shiny_species
      grind_state.options.card_opts.custom_shiny_card_priority = opts.custom_shiny_card_priority
      grind_state.options.card_opts.shiny_prismatic = opts.shiny_prismatic
      grind_state.options.card_opts.fallback_hand_card = opts.fallback_hand_card
      grind_state.options.card_opts.cur_ball = world.cur_ball or 0
    end
  end

  if (grind_state.audio_retry or grind_state.exit_check or grind_state.exit_watch) and grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.poll, grind_state, ctx, sc, frame_dt, kibo_hk and kibo_hk.active)
  end

  if grind_state.running then
    local allowed = sc and sc.mode == "world"
    local pause_reason = sc and (sc.mode == "story" and "剧情播放中"
      or sc.mode == "map" and "大地图已打开" or "等待世界界面") or "等待进入大世界"
    local ok_k, err_k = pcall(grind_mods.auto_kibo.tick, grind_state, ctx, sc, frame_dt, allowed, pause_reason)
    if not ok_k then
      if budget_exceeded(err_k) then
        if not grind_state.budget_retry then
          grind_state.budget_retry = true
          ctx.log("一键刷怪帧超时，保留当前进度并在下一帧重试 · " .. tostring(err_k))
        end
      else
        stop_run(g, "接口异常，一键刷怪已停止", opts.keep_one_hp, ctx)
        ctx.log("一键刷怪 · " .. tostring(err_k))
      end
    else
      grind_state.budget_retry = nil
      if grind_state.killed and grind_state.killed > 0 then
        results.set_killed(grind_state.killed)
      end
      if not grind_state.running and run.active and run.mode == "grind" then
        stop_run(g, grind_state.message or "一键刷怪已停止", opts.keep_one_hp, ctx)
      end
    end
  end

  if kibo_hk and grind_mods.kibo_hotkey and sc then
    local hk_ok, hk_err = pcall(grind_mods.kibo_hotkey.update, kibo_hk, ctx, sc, frame_dt,
      run.active or grind_state.running, opts.kibo_alt_kill)
    if kibo_hk.attack_map and grind_mods.kibo_session then
      pcall(grind_mods.kibo_session.after_hotkey, grind_state, kibo_hk.attack_map)
      kibo_hk.attack_map = nil
    end
    if not hk_ok then
      if budget_exceeded(hk_err) then
        if not kibo_hk.budget_retry then
          kibo_hk.budget_retry = true
          ctx.log("快捷击杀(Alt+右键)帧超时，保留进度并在下一帧重试 · " .. tostring(hk_err))
        end
      else
        pcall(grind_mods.kibo_hotkey.reset, kibo_hk, sc)
        ctx.log("快捷击杀(Alt+右键) · " .. tostring(hk_err))
      end
    else
      kibo_hk.budget_retry = nil
    end
  end
  return false
end

function mod.on_tick(ctx, dt)
  local frame_dt = math.min(math.max(tonumber(dt) or 0.016, 0), 1.0)
  runtime.elapsed = runtime.elapsed + frame_dt
  local g = ctx.game
  if not g then return end
  if not grind_frame then
    grind_frame = { g = g, expired = grind_frame_expired }
  else
    grind_frame.g = g
  end
  grind_frame.spent = false
  local fnow = grind_frame_now()
  grind_frame.deadline = fnow and (fnow + GRIND_FRAME_BUDGET) or nil

  -- 即使巡回已停止，也继续写入尚未返回的出卡、退卡和放生结果。
  if runtime.helper_ready and runtime.elapsed >= next_audit then
    next_audit = runtime.elapsed + (run.active and 0.5 or 2.0)
    world_state.flush_audit(g, ctx)
    results.flush(ctx)
  end

  -- 动作指令按 0.25s 检查；其余几十项配置按 1.0s 缓存读取，避免每帧(60FPS)执行上千次 INI 磁盘读取。
  local pending_action = ""
  -- 轮询一键每日 RunOnce Job 协议（daily_job.ini），仅在内存中临时覆盖配置，绝不修改 options.ini
  if runtime.elapsed >= active_daily.next_poll_at then
    active_daily.next_poll_at = runtime.elapsed + DAILY_POLL_GAP
    local job = daily_job.poll_file(ctx, active_daily.id)
    if job then
      local sig = job.id .. ":" .. job.action
      if sig ~= active_daily.last_cmd_sig then
        active_daily.last_cmd_sig = sig
        if job.action == "stop" then
          if active_daily.id == job.id then
            pending_action = "stop"
            daily_finish(ctx, "stopped", "收到一键每日停止指令", "")
          end
        elseif job.action == "start" then
          active_daily.id = job.id
          active_daily.overrides = job.options or {}
          -- RunOnce 防死循环兜底：巡回按是否双图限定 1～2 轮，刷怪若为无限循环则本次改为清完一轮即停
          local m = tostring(active_daily.overrides.mode or "tour"):lower()
          if m == "tour" or m == "route" or m == "dex" or m == "work" or m == "nearby" then
            local dm_raw = tostring(active_daily.overrides.dual_map or "true"):lower()
            local is_dual = (dm_raw ~= "false" and dm_raw ~= "0")
            local mp = tonumber(active_daily.overrides.max_passes)
            if mp == nil or mp <= 0 or (m == "tour" and mp > 2) then
              active_daily.overrides.max_passes = is_dual and "2" or "1"
            end
          elseif m == "grind" then
            local sm = tostring(active_daily.overrides.kibo_stop_mode or "loop"):lower()
            if sm == "" or sm == "loop" then
              active_daily.overrides.kibo_stop_mode = "once"
            end
          end
          active_daily.started = false
          active_daily.last_result_sig = ""
          active_daily.next_report_at = 0
          local ectx = effective_ctx(ctx)
          cached_opts = config.read_opts(ectx)
          next_opts = runtime.elapsed + OPTS_GAP
          active_daily.mode = cached_opts.mode
          daily_job.write_result(active_daily, ctx, job.id, "accepted", "init", "已接收一键每日任务，准备启动…", "", "")
          if cached_opts.mode == "grind" then
            pending_action = "grind_start"
          elseif cached_opts.mode == "boss" then
            pending_action = "boss_clear_now"
          else
            pending_action = "start"
          end
          if ctx and type(ctx.log) == "function" then
            ctx.log(string.format("一键每日 · 接单 id=%s mode=%s action=%s", job.id, tostring(cached_opts.mode), pending_action))
          end
        end
      end
    end
  end

  if pending_action == "" and runtime.elapsed >= next_action_check then
    next_action_check = runtime.elapsed + ACTION_CHECK_GAP
    local rev = config.cfg_str(ctx, "revision", "")
    if rev ~= "" then
      local act = config.cfg_str(ctx, "action", "")
      local act_seq = rev .. ":" .. act
      if act ~= "" and act_seq ~= last_action_seq then
        last_action_seq = act_seq
        pending_action = act
        cached_opts = config.read_opts(effective_ctx(ctx))
        next_opts = runtime.elapsed + OPTS_GAP
        runtime.next_protect_snapshot = 0
      end
    end
  end
  if cached_opts == nil or runtime.elapsed >= next_opts then
    cached_opts = config.read_opts(effective_ctx(ctx))
    next_opts = runtime.elapsed + OPTS_GAP
  end
  local opts = cached_opts

  if pending_action == "" and deferred_action ~= "" then
    pending_action = deferred_action
  end
  if pending_action == "stop" then
    deferred_action = ""
    global_reconnect_wait.active = false
    if runtime.tp_trace then ctx.log("巡回传送诊断 · 已手动停止 阶段=" .. run.phase) end
    if grind_scene and grind_scene.own_transfer then grind_scene.own_transfer.stopped = true end
    if run.active and run.mode == "grind" then
      ctx.log(string.format("一键刷怪停止 · 已击杀%d只 已抓捕%d只 已保留%d只",
        grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0))
    elseif run.active then
      ctx.log(string.format("巡回停止 · 已抓%d只 评分达标%d只 不达标%d只 已确认放生%d只（截至最近一次检查）",
        run.caught, run.work_passed, run.work_missed, run.released))
    end
    stop_run(g, "已手动停止", opts.keep_one_hp, ctx)
    daily_finish(ctx, "stopped", "已手动停止", "")
    if runtime.helper_ready then world_state.flush_audit(g, ctx) end
    results.flush(ctx)
    report(ctx, "idle", status_summary())
    return
  end
  -- 非停止动作在真正进入执行分支前暂存为 deferred_action，防止读图/桥接未就绪/重连等待提前 return 导致丢单。
  if pending_action ~= "" and pending_action ~= "stop" then
    deferred_action = pending_action
  end

  -- 传送确认不受 world_ready 瞬时波动或节流限制。
  if run.tp_holding and runtime.helper_ready then
    local tstate = call_bridge(g, "tp_tick()")
    if tstate ~= "holding" then
      run.tp_holding = false
      if tstate == "done" then
        runtime.tp_since_cleanup = runtime.tp_since_cleanup + 1
        runtime.tps_since_reload = runtime.tps_since_reload + 1
        -- 落地瞬间立即清除就绪/锁血节流，并在当帧直接补一次常驻锁 1 血，
        -- 杜绝刚落到首领面前 4m 时被出战奇波 + 倍攻在锁血生效前秒杀。
        next_ready_check = 0
        next_keep_hp = 0
        if opts.keep_one_hp then
          local lock_r = math.max(opts.keep_hp_radius or 35, 50)
          pcall(call_bridge, g, string.format("keep_one_hp_pass(%.1f,%s,%s,false)",
            lock_r, tostring(opts.keep_hp_boss), tostring(opts.keep_hp_special_only)))
        end
      end
      if runtime.tp_trace then
        local diag = call_bridge(g, "tp_diagnostics()")
        ctx.log("巡回传送诊断 · 结束 结果=" .. tostring(tstate) .. " " .. tostring(diag))
        runtime.tp_trace.observe_until = runtime.elapsed + 12.0
      end
      if tstate == "done" and not run.active then
        run.note = "已安全着陆"
      elseif tstate ~= "done" then
        run.note = "传送中断: " .. tostring(tstate)
        -- 远距离读图可能刚超过传送超时阈值但仍在加载尾部，保留缓冲并重置读图计时防止下一帧误判离开大世界。
        runtime.tp_recover_until = runtime.elapsed + 20.0
        if unready_since > 0 then unready_since = runtime.elapsed end
        if run.active and run.phase == "landing" then
          run.stop_idx = run.stop_idx + 1
          run.phase = "travel"
        elseif run.active and run.phase == "approach" then
          if run.approach_target_uuid then
            run.approach_tries[run.approach_target_uuid] = CATCH_APPROACH_MAX_TRIES
          end
          run.approach_target_uuid = nil
          run.phase = "work"
          run.wait_until = runtime.elapsed + 0.35
        elseif run.active and run.phase == "revive_return" then
          run.phase = "work"
          run.wait_until = runtime.elapsed + 0.5
        end
      else
        runtime.tp_recover_until = runtime.elapsed + 10.0
      end
    end
  end

  -- 远距离传送/区块流式加载瞬间 world_ready 可能短暂返回 false，给予宽限期避免刚传过去就被误停
  local function handle_world_unready()
    if run.active then
      local loading_phase = run.mode == "grind" or run.phase == "map_wait" or run.phase == "reload_out" or run.phase == "reload_back" or run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return" or run.phase == "landing" or run.phase == "approach" or run.phase == "settle" or run.tp_holding or runtime.elapsed < runtime.tp_recover_until
      local grace = loading_phase and 35.0 or 10.0
      if unready_since == 0 then unready_since = runtime.elapsed end
      if runtime.tp_trace and not runtime.tp_trace.unready_logged then
        runtime.tp_trace.unready_logged = true
        ctx.log("巡回传送诊断 · 场景暂不可用 阶段=" .. run.phase)
      end
      if (runtime.elapsed - unready_since) < grace then
        if runtime.helper_ready and (runtime.elapsed - unready_since) >= 3.0 and (runtime.elapsed - last_unready_ui_log) >= 15.0 then
          last_unready_ui_log = runtime.elapsed
          local ok_ui, blocking = pcall(call_bridge, g, "top_blocking_ui()")
          if ok_ui and type(blocking) == "string" and blocking ~= "" and blocking ~= RELOAD_SENTINEL then
            ctx.log("巡回传送诊断 · 顶层界面遮挡=" .. blocking)
          end
        end
        report(ctx, "running", status_summary("等待场景加载…"))
        return
      end
      if runtime.helper_ready then pcall(call_bridge, g, "clear_hp_locks()") end
      stop_run(g, "离开大世界，已自动停止", false, ctx)
      last_world = 0
      runtime.logged_empty_scan = false
      unready_since = 0
      report(ctx, "waiting_world", "离开大世界，已停止巡回")
      return
    end
    if last_world ~= 0 then
      if runtime.helper_ready then pcall(call_bridge, g, "clear_hp_locks()") end
      if kibo_hk and grind_mods.kibo_hotkey then pcall(grind_mods.kibo_hotkey.reset, kibo_hk, grind_scene) end
      last_world = 0
      runtime.logged_empty_scan = false
    end
    report(ctx, "waiting_world", "等待进入大世界…")
  end

  -- 落地/读图尾段（world_ready 尚未回正前的极短窗口）如果开启了常驻锁 1 血，也持续抢先给刚流式加载出的首领上锁
  if run.active and opts.keep_one_hp and runtime.helper_ready and (run.phase == "landing" or run.phase == "settle") and runtime.elapsed >= next_keep_hp then
    next_keep_hp = runtime.elapsed + KEEP_HP_GAP_ACTIVE
    local lock_r = math.max(opts.keep_hp_radius or 35, 50)
    pcall(call_bridge, g, string.format("keep_one_hp_pass(%.1f,%s,%s,false)",
      lock_r, tostring(opts.keep_hp_boss), tostring(opts.keep_hp_special_only)))
  end

  local function parse_disconnect_signal(str)
    if type(str) ~= "string" then return nil end
    local tag, pname, detail = str:match("^(DISCONNECT_[A-Z]+)|([^|]*)|(.*)$")
    if tag then return tag, pname, detail end
    local legacy = str:match("^DISCONNECT|(.*)$")
    if legacy then return "DISCONNECT_FATAL", "pageNetCommonTip", legacy end
    return nil
  end

  local function read_global_reconnect()
    if not runtime.helper_ready then return nil end
    local ok_r, raw = pcall(call_bridge, g, "global_reconnect_status()")
    if not ok_r or type(raw) ~= "string" or raw == "" or raw == "off" or raw == RELOAD_SENTINEL then
      return nil
    end
    local phase, act_s, scope_s, att_s, max_s, succ_s = raw:match("^([^|]+)|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)$")
    if not phase then return nil end
    return {
      phase = phase,
      active = (act_s == "1"),
      in_scope = (scope_s == "1"),
      attempt = tonumber(att_s) or 0,
      max_attempts = tonumber(max_s) or 4,
      success_count = tonumber(succ_s) or 0,
    }
  end

  local function resume_after_global_reconnect()
    global_reconnect_wait.active = false
    unready_since = 0
    runtime.tp_recover_until = runtime.elapsed + 8.0
    next_ready_check = 0
    pcall(world_state.refresh_world, g)
    if run.active then
      if run.mode == "grind" then
        grind_state.current = nil
        grind_state.consecutive_load_stalls = 0
        grind_state.cooldowns = {}
        grind_state.hard_cooldowns = {}
        grind_state.waiting_respawn = false
        grind_state.scan_in = 0
        if grind_scene then
          grind_scene.kibo_scan = nil
          if grind_mods.kibo_actions and grind_mods.kibo_actions.begin_scan then
            pcall(grind_mods.kibo_actions.begin_scan, grind_scene)
          end
        end
      else
        run.current_target = nil
        run.tp_holding = false
        run.empty_confirm_since = 0
        run.empty_confirm_scans = 0
        if run.phase == "catch_wait" or run.phase == "approach" or run.phase == "landing" then
          run.phase = "work"
        end
        run.wait_until = runtime.elapsed + 0.5
        next_scan = 0
      end
      ctx.log("小玉全局断线重连已完成，恢复当前挂机任务")
      report(ctx, "running", status_summary("断线重连成功，恢复运行"))
    end
  end

  -- 协同等待小玉全局「断线自动重连」(kogyoku.reconnect) 完成：
  -- 期间暂停一切刷怪/传送动作，防止干扰重连或触发离开大世界误停。
  if global_reconnect_wait.active then
    if not run.active then
      global_reconnect_wait.active = false
    elseif (runtime.elapsed - global_reconnect_wait.started_at) >= GLOBAL_RECONNECT_WAIT_MAX then
      global_reconnect_wait.active = false
      stop_run(g, "等待断线重连超时，已自动停止", false, ctx)
      report(ctx, "idle", "等待断线重连超时，已自动停止")
      return
    else
      if runtime.elapsed >= global_reconnect_wait.next_poll_at then
        global_reconnect_wait.next_poll_at = runtime.elapsed + GLOBAL_RECONNECT_POLL_GAP
        local gr = read_global_reconnect()
        if not gr then
          global_reconnect_wait.active = false
          stop_run(g, "全局断线自动重连未开启，已自动停止", false, ctx)
          report(ctx, "idle", "全局断线自动重连已关闭，已保留弹窗并停止")
          return
        elseif gr.phase == "fatal" then
          global_reconnect_wait.active = false
          stop_run(g, "检测到不可重连断线弹窗，已自动停止", false, ctx)
          report(ctx, "idle", "检测到不可重连断线弹窗，已保留弹窗并停止")
          return
        elseif gr.phase == "exhausted" then
          global_reconnect_wait.active = false
          stop_run(g, "全局断线自动重连失败，已自动停止", false, ctx)
          report(ctx, "idle", "断线自动重连失败，已保留弹窗并停止")
          return
        elseif not gr.active then
          local wr_ok = (type(ctx.world_ready) == "function") and (ctx.world_ready() == true) or world_state.refresh_world(g)
          if wr_ok and (gr.success_count > global_reconnect_wait.base_success_count or (runtime.elapsed - global_reconnect_wait.started_at) >= 3.0) then
            resume_after_global_reconnect()
            return
          end
        end
        local att_txt = gr.attempt > 0
          and string.format("等待小玉全局自动重连（第 %d/%d 次）…", gr.attempt, gr.max_attempts)
          or "等待小玉全局自动重连…"
        report(ctx, "running", att_txt)
      end
      return
    end
  end

  -- 巡回/放生排空期间自动关闭「材料返还」/获宠/不可星结等全屏模态弹窗；
  -- 必须置于 world_ready() 检查之前，防止断线弹窗遮挡主界面导致漏检或误关！
  local need_dismiss = run.active or ((run.upkeep_drain_until or 0) > runtime.elapsed)
  if need_dismiss and runtime.helper_ready and runtime.elapsed >= next_popup_dismiss then
    next_popup_dismiss = runtime.elapsed + POPUP_DISMISS_GAP
    local ok_d, closed = pcall(call_bridge, g, "dismiss_popups(true)")
    if ok_d and type(closed) == "string" and closed ~= "" and closed ~= RELOAD_SENTINEL then
      local dc_tag, _, dc_detail = parse_disconnect_signal(closed)
      if dc_tag == "DISCONNECT_FATAL" then
        ctx.log("检测到不可重连断线弹窗（顶号/维护/封禁/需重登），已保留弹窗并自动停止 · " .. tostring(dc_detail))
        if run.active then
          stop_run(g, "检测到不可重连断线弹窗，已自动停止", false, ctx)
          report(ctx, "idle", "检测到不可重连断线弹窗，已保留弹窗并停止运行")
          return
        else
          run.upkeep_drain_until = 0
        end
      elseif dc_tag == "DISCONNECT_RETRY" then
        local gr = run.active and read_global_reconnect() or nil
        if run.active and gr and (gr.active or gr.in_scope) and gr.phase ~= "fatal" and gr.phase ~= "exhausted" then
          if run.tp_holding then
            pcall(call_bridge, g, "tp_cancel()")
            run.tp_holding = false
          end
          global_reconnect_wait.active = true
          global_reconnect_wait.started_at = runtime.elapsed
          global_reconnect_wait.next_poll_at = runtime.elapsed + GLOBAL_RECONNECT_POLL_GAP
          global_reconnect_wait.base_success_count = gr.success_count
          ctx.log("检测到断线重试弹窗，已暂停并交由小玉全局「断线自动重连」接管 · " .. tostring(dc_detail))
          report(ctx, "running", "等待小玉全局自动重连…")
          return
        end
        ctx.log("检测到游戏断线重连弹窗，已保留弹窗并自动停止（可在小玉「游戏控制」开启断线自动重连） · " .. tostring(dc_detail))
        if run.active then
          stop_run(g, "检测到游戏断线重连弹窗，已自动停止", false, ctx)
          report(ctx, "idle", "检测到游戏断线重连弹窗，已保留弹窗并停止运行")
          return
        else
          run.upkeep_drain_until = 0
        end
      else
        ctx.log("自动关闭游戏弹窗 · " .. closed)
        -- 弹窗关闭后立即触发一次 world_ready 复查，不空等节流窗口
        next_ready_check = 0
      end
    end
  end

  -- 先通过宿主只读接口判断大世界是否就绪（按 0.25s/0.5s 节流缓存，避免每帧创建 IL2CPP GCHandle）
  if type(ctx.world_ready) == "function" then
    if pending_action ~= "" or runtime.elapsed >= next_ready_check then
      cached_world_ready = ctx.world_ready() == true
      next_ready_check = runtime.elapsed + (run.active and READY_GAP_ACTIVE or READY_GAP_IDLE)
    end
    if not cached_world_ready then
      -- 若小玉全局自动重连正在执行，立即转入协同等待，不计入离开大世界宽限超时
      if run.active and runtime.helper_ready then
        local gr = read_global_reconnect()
        if gr and gr.active then
          global_reconnect_wait.active = true
          global_reconnect_wait.started_at = runtime.elapsed
          global_reconnect_wait.next_poll_at = runtime.elapsed + GLOBAL_RECONNECT_POLL_GAP
          global_reconnect_wait.base_success_count = gr.success_count
          ctx.log("检测到小玉全局「断线自动重连」正在运行，暂停当前挂机等待恢复")
          report(ctx, "running", "等待小玉全局自动重连…")
          return
        end
      end
      if (grind_state.audio_retry or grind_state.exit_check) and grind_mods.kibo_session then
        pcall(grind_mods.kibo_session.poll, grind_state, ctx, nil, frame_dt, false)
      end
      handle_world_unready()
      return
    end
  end

  -- 处理快捷键（仅边沿触发，校验修饰键；触发前刷新最新配置与世界状态）
  if type(ctx.key_down) == "function" then
    if opts.hk_toggle.vk > 0 then
      local down = config.hotkey_pressed(ctx, opts.hk_toggle)
      if down and not key_down_toggle then
        opts = config.read_opts(ctx)
        cached_opts = opts
        next_opts = runtime.elapsed + OPTS_GAP
        if run.active then
          stop_run(g, "快捷键已停止", opts.keep_one_hp, ctx)
        elseif world_state.ensure_bridge(g) and world_state.refresh_world(g) then
          start_run(g, opts, false, false, false, ctx)
        end
      end
      key_down_toggle = down
    end
    if opts.hk_once.vk > 0 then
      local down = config.hotkey_pressed(ctx, opts.hk_once)
      if down and not key_down_once then
        opts = config.read_opts(ctx)
        cached_opts = opts
        next_opts = runtime.elapsed + OPTS_GAP
        if world_state.ensure_bridge(g) and world_state.refresh_world(g) then
          start_run(g, opts, true, false, false, ctx)
        end
      end
      key_down_once = down
    end
    if opts.hk_hp.vk > 0 then
      local down = config.hotkey_pressed(ctx, opts.hk_hp)
      if down and not key_down_hp then
        opts = config.read_opts(ctx)
        cached_opts = opts
        next_opts = runtime.elapsed + OPTS_GAP
        if world_state.ensure_bridge(g) then
          call_bridge(g, string.format("keep_one_hp_pass(%.1f,%s,%s,false)",
            opts.keep_hp_radius, tostring(opts.keep_hp_boss), tostring(opts.keep_hp_special_only)))
        end
      end
      key_down_hp = down
    end
  end

  -- 每帧驱动一键刷怪引擎、音量/脱战守护与大世界 Alt+右键 快捷击杀（不受 xLua TICK_GAP 阻塞）
  if tick_grind_and_hotkey(g, ctx, opts, frame_dt) then
    return
  end
  if run.active and run.mode == "grind" then
    unready_since = 0
    -- 刷怪停止条件检查：限时停止（timed）或清完一轮即停（once）
    local gmode = run.grind_stop_mode or opts.kibo_stop_mode or "loop"
    if gmode == "timed" and (run.grind_started_at or 0) > 0 and (runtime.elapsed - run.grind_started_at) >= (run.grind_stop_sec or 1200) then
      local mins = math.floor(((runtime.elapsed - run.grind_started_at) + 30) / 60)
      local sum = string.format("定时刷怪已完成（%d 分钟 · 击杀 %d · 抓捕 %d · 保留 %d）",
        mins, grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0)
      stop_run(g, sum, opts.keep_one_hp, ctx)
      report(ctx, "idle", status_summary())
      sync_daily_progress(ctx)
      return
    elseif gmode == "once" and grind_state.round_complete and not grind_state.dual_switch then
      local sum = string.format("刷怪完成本轮（击杀 %d · 抓捕 %d · 保留 %d）",
        grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0)
      stop_run(g, sum, opts.keep_one_hp, ctx)
      report(ctx, "idle", status_summary())
      sync_daily_progress(ctx)
      return
    end
    if runtime.helper_ready and runtime.elapsed >= grind_lock_check_at then
      grind_lock_check_at = runtime.elapsed + 1.0
      if call_bridge(g, "lock_owner()") ~= "kogyoku.capture" then
        stop_run(g, "已被其他模组接管，已自动停止", opts.keep_one_hp, ctx)
      else
        pcall(world_state.refresh_world, g)
      end
    end
    report(ctx, run.active and "running" or "idle", status_summary())
    sync_daily_progress(ctx)
    return
  end

  if runtime.elapsed < next_tick and pending_action == "" then
    if kibo_hk and kibo_hk.message and kibo_hk.message ~= "" then
      report(ctx, run.active and "running" or "idle", status_summary())
    end
    return
  end
  if run.active then
    next_tick = runtime.elapsed + TICK_GAP
  elseif opts.keep_one_hp then
    next_tick = runtime.elapsed + IDLE_KEEP_HP_TICK_GAP
  else
    next_tick = runtime.elapsed + IDLE_TICK_GAP
  end

  if not world_state.ensure_bridge(g) then
    if run.active then
      handle_world_unready()
    else
      report(ctx, "waiting_bridge", "等待游戏 Lua 环境就绪…")
    end
    return
  end

  local ok_world = world_state.refresh_world(g)
  if not ok_world then
    handle_world_unready()
    return
  end
  unready_since = 0
  last_world = world.id
  world_state.write_score_recommendation(g, ctx, opts)
  if runtime.tp_trace and runtime.tp_trace.observe_until then
    local dx, dy, dz = world.x - runtime.tp_trace.x, world.y - runtime.tp_trace.y, world.z - runtime.tp_trace.z
    local offset = math.sqrt(dx * dx + dy * dy + dz * dz)
    if not runtime.tp_trace.observed or (not runtime.tp_trace.displaced and (world.id ~= runtime.tp_trace.world or offset > 25)) then
      ctx.log(string.format("巡回传送诊断 · 实际位置 地图=%d 坐标=(%.2f,%.2f,%.2f) 距目标=%.2f 阶段=%s",
        world.id, world.x, world.y, world.z, offset, run.phase))
      runtime.tp_trace.observed = true
      runtime.tp_trace.displaced = world.id ~= runtime.tp_trace.world or offset > 25
    end
    if runtime.elapsed >= runtime.tp_trace.observe_until then runtime.tp_trace = nil end
  end

  -- 执行其余动作按钮指令（进入执行分支时清空已暂存的延迟动作，防止重复触发）
  if pending_action ~= "" then
    deferred_action = ""
  end
  if pending_action == "start" then
    local started = start_run(g, opts, false, false, false, ctx)
    ctx.log(string.format("巡回传送诊断 · 启动 版本=%s 模式=%s 工种=%s 筛选模式=%s 达标线=%s 地图=%d 星识等级=%d 结果=%s %s",
      BUILD_VERSION, opts.mode, opts.work_job_spec or tostring(opts.work_job), opts.work_score_mode,
      run.result_threshold_spec or tostring(opts.work_min_score), world.id, world.player_lv or 0, tostring(started), run.note))
    if not started and active_daily.id ~= "" then
      local note = tostring(run.note or "")
      if note:find("没有", 1, true) or note:find("已全部", 1, true) or note:find("空", 1, true) then
        daily_finish(ctx, "done", note, "")
      else
        daily_finish(ctx, "error", note, note ~= "" and note or "未能启动星结巡回")
      end
    end
  elseif pending_action == "grind_start" then
    local started = start_run(g, opts, false, false, true, ctx)
    ctx.log(string.format("一键刷怪 · 快捷启动 地图=%d 结果=%s %s", world.id, tostring(started), run.note))
    if not started and active_daily.id ~= "" then
      daily_finish(ctx, "error", tostring(run.note or ""), tostring(run.note or "未能启动一键刷怪"))
    end
  elseif pending_action == "boss_clear_now" then
    local started = start_run(g, opts, false, true, false, ctx)
    ctx.log(string.format("一键清今日首领 · 地图=%d 结果=%s %s", world.id, tostring(started), run.note))
    if not started and active_daily.id ~= "" then
      local note = tostring(run.note or "")
      if note:find("已全部", 1, true) or note:find("0/5", 1, true) or note:find("没有", 1, true) then
        daily_finish(ctx, "done", note, "")
      else
        daily_finish(ctx, "error", note, note ~= "" and note or "未能启动首领清次")
      end
    end
  elseif pending_action == "catch_once" then
    start_run(g, opts, true, false, false, ctx)
  elseif pending_action == "tp_special" then
    tp_to_special(g, ctx)
  elseif pending_action == "craft_now" then
    craft_card_now(g, ctx, opts)
  elseif pending_action == "cleanup_now" then
    cleanup_cache_now(g, ctx)
  elseif pending_action == "scan" then
    world_state.refresh_scan(g, ctx, true)
    local sp_cnt, dex_cnt = 0, 0
    for _, m in ipairs(runtime.last_monsters) do
      if m.special > 0 then sp_cnt = sp_cnt + 1 end
      if not m.in_dex then dex_cnt = dex_cnt + 1 end
    end
    run.note = string.format("已刷新扫描（共 %d 只 · 特殊 %d · 未图鉴 %d）", #runtime.last_monsters, sp_cnt, dex_cnt)
  end

  if run.active and run.mode == "grind" then
    report(ctx, "running", status_summary())
    return
  end

  -- 常驻锁 1 血（KeepOneHp）：巡回运行期提频至 0.20s，待机保持 0.80s
  if opts.keep_one_hp then
    if runtime.elapsed >= next_keep_hp then
      next_keep_hp = runtime.elapsed + (run.active and KEEP_HP_GAP_ACTIVE or KEEP_HP_GAP)
      call_bridge(g, string.format("keep_one_hp_pass(%.1f,%s,%s,false)",
        opts.keep_hp_radius, tostring(opts.keep_hp_boss), tostring(opts.keep_hp_special_only)))
    end
  else
    if next_keep_hp > 0 then
      call_bridge(g, "clear_hp_locks()")
      next_keep_hp = 0
    end
  end

  -- 周期只读扫描（RarityScan + CaptureBook）：待机态降频到 4s，减少无谓 DoString 与 GC 压力
  if not run.active and runtime.elapsed >= next_scan then
    next_scan = runtime.elapsed + IDLE_SCAN_GAP
    world_state.refresh_scan(g, ctx)
  end

  -- 跨模组互斥：若已被采集助手等接管传送锁，则优雅停止
  if run.active and call_bridge(g, "lock_owner()") ~= "kogyoku.capture" then
    stop_run(g, "已被其他模组接管，已自动停止", opts.keep_one_hp, ctx)
  end

  -- 推进巡回/捕捉状态机
  tour_runner.step_run(g, ctx, opts)

  -- 后勤闭环：自动制卡 + 安全自动放生（含停跑后短时排空，确保最后几只奇波不丢单）
  local draining_upkeep = (not run.active) and ((run.upkeep_drain_until or 0) > runtime.elapsed)
  if (run.active or draining_upkeep or (run.result_job or 0) > 0) and runtime.elapsed >= next_upkeep then
    next_upkeep = runtime.elapsed + UPKEEP_GAP
    if run.active and opts.auto_craft then
      local normal_order = planner.effective_card_order(opts.normal_card_priority, opts.normal_ball, false)
      local cid = normal_order[1] or 0
      if cid > 0 then
        call_bridge(g, string.format("craft_card(%d,%d)", cid, opts.craft_target))
      end
    end
    local release_mode = 0
    if run.active then
      release_mode = world_state.effective_release_mode(run.mode, opts)
      run.release_mode_snapshot = release_mode
      world_state.sync_upkeep_job_policy(run.mode, opts, release_mode)
    elseif draining_upkeep then
      release_mode = run.release_mode_snapshot or 0
    end
    local has_result_jobs = (run.result_job_spec and run.result_job_spec ~= "") or (run.result_job or 0) > 0
    if release_mode > 0 or has_result_jobs then
      local other_mode = run.result_other_work_mode or opts.protect_other_work_mode or "auto"
      if other_mode ~= "fixed" then other_mode = "auto" end
      local max_spec = planner.work_max_spec(world.player_lv or 0)
      local job_spec = (run.result_job_spec and run.result_job_spec ~= "") and run.result_job_spec
        or ((run.result_job or 0) > 0 and tostring(run.result_job) or "")
      local th_arg = (run.result_threshold_spec and run.result_threshold_spec ~= "") and run.result_threshold_spec
        or tostring(run.result_threshold or opts.work_min_score)
      local flush_batch = (not run.active) or draining_upkeep
        or run.phase == "respawn_wait" or run.phase == "map_wait" or run.phase == "reload_out"
      local ures = call_bridge(g, string.format("upkeep_step(%d,%q,%q,%d,%d,%d,%d,%d,%d,%q,%q,%d,%s)",
        release_mode, job_spec, th_arg, opts.protect_s_count, opts.protect_ss_count,
        opts.protect_sss_count, opts.protect_rank_group, opts.protect_rank_group_count,
        run.result_other_work_threshold or opts.protect_other_work_score, other_mode, max_spec,
        RELEASE_BATCH_MIN, flush_batch and "true" or "false"))
      if type(ures) == "string" then
        local _, rel, wp, wm, wnote = ures:match("^([^|]*)|(%d+)|(%d+)|(%d+)|(.*)$")
        if rel then
          run.released = tonumber(rel) or run.released
          run.work_passed = tonumber(wp) or run.work_passed
          run.work_missed = tonumber(wm) or run.work_missed
          if wnote and wnote ~= "" then run.work_note = wnote end
        end
      end
    end
    if draining_upkeep then
      local left = tonumber(call_bridge(g, "upkeep_pending_count()")) or 0
      if left <= 0 then
        run.upkeep_drain_until = 0
      end
    end
  end

  local prog_point = math.min(run.stop_idx, #run.route)
  local prog_max = ((world_state.is_boss_clear_tour(run.mode, opts) and run.boss_clear_all) or world_state.is_dex_only_tour(run.mode, opts)) and 0 or math.max(1, run.max_passes)
  local prog_pass = (prog_max > 0) and math.min(run.pass_done + 1, prog_max) or (run.pass_done + 1)
  if run.phase == "respawn_wait" then
    prog_point = #run.route
    prog_pass = math.max(1, run.pass_done)
  end
  results.progress(prog_point, #run.route, prog_pass, prog_max)
  sync_daily_progress(ctx)
  report(ctx, run.active and "running" or "idle", status_summary())
end

function mod.on_stop(ctx)
  global_reconnect_wait.active = false
  if active_daily.id ~= "" then
    daily_finish(ctx, "stopped", "模组已停用", "")
  end
  results.finish("stopped", "模组已停用")
  local g = ctx and ctx.game
  if grind_state.running and grind_mods.auto_kibo then
    pcall(grind_mods.auto_kibo.stop, grind_state, "模组已停用", grind_scene)
  end
  if ctx and type(ctx.write_state) == "function" then
    local now = (type(ctx.now) == "function") and (tonumber(ctx.now()) or 0) or 0
    pcall(grind_respawn.flush, grind_respawn_store, ctx.write_state, now, true)
  end
  if grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.unload, grind_state, ctx, grind_scene)
  end
  if kibo_hk and grind_mods.kibo_hotkey then
    pcall(grind_mods.kibo_hotkey.reset, kibo_hk, grind_scene)
  end
  if g and runtime.helper_ready then
    pcall(call_bridge, g, "tp_cancel()")
    pcall(call_bridge, g, "catch_stop()")
    pcall(call_bridge, g, "clear_hp_locks()")
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
    world_state.flush_audit(g, ctx)
  end
  results.flush(ctx)
  run.tp_holding = false
  run.active = false
  run.phase = "idle"
  global_reconnect_wait.active = false
  run.reload = nil
  grind_scene = nil
  kibo_hk = nil
  runtime.helper_ready = false
  return true
end

return mod
