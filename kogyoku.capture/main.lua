-- kogyoku.capture / 奇波刷怪星结（外置合并版）
-- 合并整合：RouteCapture + BossKibo + WorkKibo + RarityScan + CaptureBook + KeepOneHp
-- 仅作为手动导入的外置模组使用，所有修改（锁血/在途星结）在停止或离图时立即清理。

local BRIDGE_SRC = require("game_bridge")
local planner = require("planner")
local results = require("results")
local grind_targets = require("grind_targets")
local grind_world = require("grind_world")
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
local PROTECT_SNAPSHOT_GAP_ACTIVE = 3.0
local PROTECT_SNAPSHOT_GAP_IDLE = 15.0
local CLEANUP_EVERY_TPS = 10
local VRAM_CHECK_GAP = 30.0
local VRAM_RELOAD_COOLDOWN = 600.0
local VRAM_RELOAD_MIN_TPS = 5
local VRAM_RELOAD_MIN_GROWTH_MB = 512.0
local VRAM_RELOAD_OUT_TIMEOUT = 45.0
local VRAM_RELOAD_BACK_RETRY = 40.0
local VRAM_RELOAD_BACK_TIMEOUT = 80.0
local BRIDGE_VER = tonumber(BRIDGE_SRC:match("M%._ver%s*=%s*(%d+)")) or 41
local UNCATCHABLE_WAIT_SEC = 1.8
local UNCATCHABLE_LOW_HP_WAIT_SEC = 0.6
local CATCH_APPROACH_DIST = 28.0
local CATCH_DIRECT_THROW_MAX_DIST = 30.0
local CATCH_APPROACH_MAX_TRIES = 2
local EARLY_LEAVE_CONFIRM_SEC = 2.0
local WORK_CLEARED_LEAVE_SEC = 1.0
local EARLY_LEAVE_MIN_SCANS = 2
local RELEASE_BATCH_MIN = 6
local NEARBY_RETRY_COOLDOWN = 30.0
local UPKEEP_DRAIN_SEC = 25.0
local GLOBAL_RECONNECT_WAIT_MAX = 105.0
local GLOBAL_RECONNECT_POLL_GAP = 0.8
local REVIVE_CHECK_GAP = 0.8
local REVIVE_OUT_TIMEOUT = 25.0
local REVIVE_HEAL_TIMEOUT = 12.0
local REVIVE_OUT_SETTLE = 1.5
local REVIVE_BACK_RETRY = 12.0
local REVIVE_BACK_TIMEOUT = 30.0
local REVIVE_BACK_SETTLE = 1.5
local REVIVE_COOLDOWN = 8.0
local RELOAD_SENTINEL = "__KOGYOKU_CAPTURE_RELOAD__"

-- 一键刷怪（grind）与大世界 Alt+右键 快捷击杀子引擎（按需加载）
local grind_mods = {}
local grind_scene = nil
local grind_state = { running = false }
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

local lua_mgr = nil
local helper_ready = false
local elapsed = 0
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
    if elapsed >= active_daily.next_report_at then
      active_daily.next_report_at = elapsed + DAILY_REPORT_GAP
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
local mythical_weekly_spent = {} -- [uid_str] = week_key（按北京时间周一 04:00 重置）
local mythical_weekly_loaded = false
local cached_week_key = ""
local next_week_key_check = 0
local last_action_seq = ""
local deferred_action = ""
local last_report = ""
local last_scan_json = ""
local last_score_recommendation = ""
local last_work_protect_snapshot = ""
local next_protect_snapshot = 0
local last_world = 0
local tp_since_cleanup = 0
local tps_since_reload = 0
local next_vram_check = 0
local last_map_reload_at = -9999
local vram_baseline_mb = 0
local vram_baseline_ready_at = 0
local tp_trace = nil
local logged_empty_scan = false

-- 快捷键边沿检测
local key_down_toggle = false
local key_down_once = false
local key_down_hp = false
local unready_since = 0
local last_unready_ui_log = 0
local tp_recover_until = 0

-- 运行时状态
local world = {
  id = 0, loading = false, aoi_paused = false, valid = false,
  x = 0, y = 0, z = 0, uid = 0, cur_ball = 0, cards = {},
  player_lv = 0,
}
local last_monsters = {}

local run = {
  active = false,
  mode = "nearby",
  phase = "idle",      -- idle | travel | landing | settle | work | catch_wait | map_wait | respawn_wait | reload_out | reload_back | revive_out | revive_back
  tp_holding = false,  -- 是否正在探测落点或等待原生传送到位
  reload = nil,        -- 高显存跨图清缓存现场 { origin_world, transit_world, resume_phase, before_mb, source, ... }
  revive = nil,        -- 队伍角色阵亡回主城复活现场 { origin_world, revive_world, same_map, resume_phase, ... }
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

-- ---- 游戏 xLua 桥接调用 ----
local function lua_exec(g, code)
  lua_mgr = lua_mgr or g.find("Lens.Framework.Managers", "LuaManager")
  if not lua_mgr then return nil end
  local ok_s, started = pcall(g.invoke, lua_mgr, "IsLuaStarted", {})
  if not ok_s or not started then return nil end
  local ok_d, arr = pcall(g.invoke, lua_mgr, "DoString", { "System.String" }, code)
  if not ok_d or arr == nil then return nil end
  local ok_v, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
  if not ok_v then return nil end
  return val
end

local function install_bridge(g)
  local res = lua_exec(g, BRIDGE_SRC)
  if res == "ok" then
    helper_ready = true
    return true
  end
  helper_ready = false
  return false
end

local function ensure_bridge(g)
  if helper_ready then return true end
  return install_bridge(g)
end

-- 单次 DoString 调用桥接函数：仅在游戏重载清空 package.loaded 或版本升级时才重新安装并重试一次，
-- 避免每次调用额外发一次版本探测 DoString。
local function call_bridge(g, expr)
  if not helper_ready and not install_bridge(g) then return nil end
  local code = 'local M=package.loaded["__kogyoku_capture"]; if not M or M._ver~=' .. BRIDGE_VER .. ' then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
  local res = lua_exec(g, code)
  if res == RELOAD_SENTINEL then
    helper_ready = false
    if install_bridge(g) then
      res = lua_exec(g, code)
    else
      return nil
    end
  end
  if res == RELOAD_SENTINEL then return nil end
  return res
end

-- 查询当前地图工作奇波固定点位的服务器刷新状态，返回 { [map_id] = true }（仅已刷新点位）
local function query_work_ready(g, world_id, route)
  local ids_csv = planner.work_live_query_ids(route)
  if ids_csv == "" then return {} end
  local raw = call_bridge(g, string.format("work_live_points(%d,%q)", world_id, ids_csv))
  return planner.parse_work_live_points(raw)
end

local function maybe_cleanup_assets(g, ctx, force)
  if not helper_ready or not g then return end
  if not force and tp_since_cleanup < CLEANUP_EVERY_TPS then return end
  local res = call_bridge(g, string.format("cleanup_assets(%s)", force and "true" or "false"))
  if res == "started" then
    local n = tp_since_cleanup
    tp_since_cleanup = 0
    if ctx and type(ctx.log) == "function" then
      ctx.log(string.format("资源回收 · 已触发异步卸载未使用流式资产（累计传送 %d 次）", n))
    end
  end
end

local function read_memory_stats(g)
  if not helper_ready or not g then return nil end
  local raw = call_bridge(g, "memory_stats()")
  if type(raw) ~= "string" or raw == "" then return nil end
  local f = {}
  for part in (raw .. "|"):gmatch("([^|]*)|") do
    f[#f + 1] = part
  end
  if #f < 6 then return nil end
  return {
    gfx_mb = tonumber(f[1]) or 0,
    vram_total_mb = tonumber(f[2]) or 0,
    unity_alloc_mb = tonumber(f[3]) or 0,
    unity_res_mb = tonumber(f[4]) or 0,
    mono_mb = tonumber(f[5]) or 0,
    source = f[6] or "none",
  }
end

local function resolve_vram_threshold_mb(mem, opts)
  local manual_gb = tonumber(opts and opts.vram_reload_gb) or 0
  if manual_gb > 0 then
    return manual_gb * 1024.0, true
  end
  local total = tonumber(mem and mem.vram_total_mb) or 0
  if total > 0 then
    local auto_mb = total * 0.72
    if auto_mb < 3584.0 then auto_mb = 3584.0 end
    if auto_mb > 9216.0 then auto_mb = 9216.0 end
    return auto_mb, false
  end
  return 6144.0, false
end

local function format_mem_source(src)
  if src == "gfx_driver" then return "显存" end
  if src == "texture_mem" then return "贴图显存" end
  if src == "unity_reserved" then return "引擎内存" end
  return "显存"
end

local card_names = {
  [1000001] = "普通", [1000002] = "奇特", [1000003] = "珍贵", [1000004] = "闪耀",
  [1000005] = "鎏光", [1000006] = "卓然", [1000007] = "精美", [1000008] = "出众",
  [1000009] = "无瑕", [1000091] = "幻彩",
}

local function flush_audit(g, ctx)
  local text = call_bridge(g, "upkeep_audit()")
  if type(text) ~= "string" then return end
  for line in text:gmatch("[^\r\n]+") do
    local id, kind, eid, name, card, score, detail, cards_spec, pet_guid =
      line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
    if not id then
      id, kind, eid, name, card, score, detail, cards_spec =
        line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
    end
    if not id then
      id, kind, eid, name, card, score, detail =
        line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
    end
    if id then
      results.event(id, kind, eid, name, card, score, detail, cards_spec, pet_guid)
    else
      ctx.log((line:gsub("卡ID=(%d+)", function(card_id)
        return "卡=" .. (card_names[tonumber(card_id)] or "未知") .. "(" .. card_id .. ")"
      end)))
    end
  end
end

-- ---- 配置读取 ----
local function cfg_bool(ctx, key, def)
  local v = ctx.setting(key, def)
  if type(v) == "boolean" then return v end
  local s = tostring(v or ""):lower()
  if s == "true" or s == "1" then return true end
  if s == "false" or s == "0" then return false end
  return def == true
end

local function cfg_num(ctx, key, def, lo, hi)
  local n = tonumber(ctx.setting(key, def)) or def
  if lo and n < lo then n = lo end
  if hi and n > hi then n = hi end
  return n
end

local function cfg_str(ctx, key, def)
  local v = ctx.setting(key, def)
  if v == nil then return def or "" end
  return tostring(v)
end

-- 小玉工具箱 ShortcutRecorder 保存的是 mygo 平台键码（F1=16..F12=27、0=40..9=49、A=50..Z=75），
-- 而 AzurLuaHost 的 key_down 吃的是 Windows 虚拟键码；这里做统一映射并兼容旧版 VK 数值。
local PLATFORM_KEY_TO_VK = {
  [16] = 0x70, [17] = 0x71, [18] = 0x72, [19] = 0x73, [20] = 0x74, [21] = 0x75,
  [22] = 0x76, [23] = 0x77, [24] = 0x78, [25] = 0x79, [26] = 0x7A, [27] = 0x7B,
  [28] = 0xBD, [29] = 0xBB, [30] = 0xBC, [31] = 0xBE, [32] = 0xBF, [33] = 0xBA,
  [34] = 0xDE, [35] = 0xDB, [36] = 0xDD, [37] = 0xDC, [38] = 0xC0, [39] = 0x5D,
}

local function parse_vk(raw)
  local s = tostring(raw or ""):upper():gsub("%s+", "")
  if s == "" or s == "NONE" or s == "UNBOUND" then return 0 end
  local n = tonumber(s)
  if n and n > 0 and n < 256 then
    n = math.floor(n)
    if PLATFORM_KEY_TO_VK[n] then return PLATFORM_KEY_TO_VK[n] end
    if n >= 40 and n <= 49 then return 0x30 + (n - 40) end
    if n >= 50 and n <= 75 then return 0x41 + (n - 50) end
    return n
  end
  local map = {
    F1 = 0x70, F2 = 0x71, F3 = 0x72, F4 = 0x73, F5 = 0x74, F6 = 0x75,
    F7 = 0x76, F8 = 0x77, F9 = 0x78, F10 = 0x79, F11 = 0x7A, F12 = 0x7B,
    ["END"] = 0x23, HOME = 0x24, INSERT = 0x2D, DELETE = 0x2E,
  }
  if map[s] then return map[s] end
  if #s == 1 then
    local b = s:byte(1)
    if (b >= 65 and b <= 90) or (b >= 48 and b <= 57) then return b end
  end
  return 0
end

-- 热键状态读取（支持 <key>_vk + ctrl/alt/shift 修饰键）
local function read_hotkey(ctx, key, def_vk)
  local vk = parse_vk(cfg_str(ctx, key .. "_vk", cfg_str(ctx, key, tostring(def_vk or ""))))
  return {
    vk = vk,
    ctrl = cfg_bool(ctx, key .. "_ctrl", false),
    alt = cfg_bool(ctx, key .. "_alt", false),
    shift = cfg_bool(ctx, key .. "_shift", false),
  }
end

local function hotkey_pressed(ctx, hk)
  if not hk or hk.vk <= 0 or type(ctx.key_down) ~= "function" then return false end
  if ctx.key_down(hk.vk) ~= true then return false end
  if hk.ctrl and ctx.key_down(0x11) ~= true then return false end
  if hk.alt and ctx.key_down(0x12) ~= true then return false end
  if hk.shift and ctx.key_down(0x10) ~= true then return false end
  return true
end

local function read_opts(ctx)
  local work_jobs = planner.parse_work_jobs(cfg_str(ctx, "work_job", "1"))
  if #work_jobs == 0 then work_jobs = { 1 } end
  local work_job_spec = planner.format_work_jobs(work_jobs)

  -- 平滑兼容旧版 6 模式配置：将旧 route / boss / dex 自动映射为新版多选 tour 模式
  local raw_mode = cfg_str(ctx, "mode", "tour")
  local mode = raw_mode
  local has_explicit_tour = (ctx.setting("tour_special", nil) ~= nil)
    or (ctx.setting("tour_boss", nil) ~= nil)
    or (ctx.setting("tour_mythical", nil) ~= nil)
    or (ctx.setting("tour_dex", nil) ~= nil)
    or (ctx.setting("tour_species", nil) ~= nil)

  local tour_special = cfg_bool(ctx, "tour_special", true)
  local tour_boss = cfg_bool(ctx, "tour_boss", true)
  local tour_mythical = cfg_bool(ctx, "tour_mythical", true)
  local tour_dex = cfg_bool(ctx, "tour_dex", false)
  local tour_species = cfg_bool(ctx, "tour_species", false)
  local legacy_myth = cfg_bool(ctx, "boss_include_mythical", false)
  local kw_raw = cfg_str(ctx, "keywords", "")

  if raw_mode == "route" or raw_mode == "boss" or raw_mode == "dex" then
    mode = "tour"
    if not has_explicit_tour then
      if raw_mode == "boss" then
        tour_special, tour_boss, tour_mythical, tour_dex, tour_species = false, true, legacy_myth, false, false
      elseif raw_mode == "dex" then
        tour_special, tour_boss, tour_mythical, tour_dex, tour_species = false, false, false, true, false
      else
        tour_special = true
        tour_boss = false
        tour_mythical = false
        tour_dex = false
        tour_species = (kw_raw ~= "")
      end
    end
  end

  local kibo_stop_mode = cfg_str(ctx, "kibo_stop_mode", "loop")
  if kibo_stop_mode ~= "once" and kibo_stop_mode ~= "timed" then
    kibo_stop_mode = "loop"
  end

  return {
    mode = mode,
    tour_special = tour_special,
    tour_boss = tour_boss,
    tour_mythical = tour_mythical,
    tour_dex = tour_dex,
    tour_species = tour_species,
    rarity_filter = cfg_str(ctx, "rarity_filter", "special"),
    keywords = kw_raw,
    range = cfg_num(ctx, "range", 45, 5, 120),
    require_catchable = cfg_bool(ctx, "require_catchable", true),
    always_catch_special = cfg_bool(ctx, "always_catch_special", true),
    press_hp = cfg_bool(ctx, "press_hp", false),
    max_tries = cfg_num(ctx, "max_tries", 4, 1, 20),
    catch_limit = cfg_num(ctx, "catch_limit", 0, 0, 9999),
    -- 选卡与制卡（normal_ball/special_ball 为旧版单卡配置，仅在未设置优先级列表时兼容回退）
    normal_card_priority = cfg_str(ctx, "normal_card_priority", ""),
    special_card_priority = cfg_str(ctx, "special_card_priority", ""),
    normal_ball = cfg_num(ctx, "normal_ball", 0, 0, 9999999),
    special_ball = cfg_num(ctx, "special_ball", 0, 0, 9999999),
    fallback_hand_card = cfg_bool(ctx, "fallback_hand_card", false),
    shiny_prismatic = cfg_bool(ctx, "shiny_prismatic", false),
    auto_craft = cfg_bool(ctx, "auto_craft", false),
    craft_target = cfg_num(ctx, "craft_target", 50, 0, 999),
    -- 巡回与首领
    settle_sec = cfg_num(ctx, "settle_sec", 2.0, 0.5, 10.0),
    stay_sec = cfg_num(ctx, "stay_sec", 8.0, 2.0, 60.0),
    max_passes = cfg_num(ctx, "max_passes", 3, 1, 99),
    respawn_wait_sec = math.floor(cfg_num(ctx, "respawn_wait_sec", 600, 0, 7200)),
    dual_map = cfg_bool(ctx, "dual_map", true),
    auto_map_reload_vram = cfg_bool(ctx, "auto_map_reload_vram", true),
    vram_reload_gb = cfg_num(ctx, "vram_reload_gb", 0.0, 0.0, 32.0),
    boss_targets = cfg_str(ctx, "boss_targets", ""),
    boss_clear_all = cfg_bool(ctx, "boss_clear_all", true),
    boss_kill_normal = cfg_bool(ctx, "boss_kill_normal", true),
    boss_catch_work_top = cfg_bool(ctx, "boss_catch_work_top", true),
    boss_include_mythical = (mode == "tour") and tour_mythical or legacy_myth,
    -- 工作奇波与自动放生（支持多选工种与分工作筛选线，编号含 1..7, 9, 11）
    work_job = work_jobs[1] or 1,
    work_jobs = work_jobs,
    work_job_spec = work_job_spec,
    work_score_mode = (cfg_str(ctx, "work_score_mode", "auto") == "manual") and "manual" or "auto",
    work_job_scores = cfg_str(ctx, "work_job_scores", ""),
    work_min_score = cfg_num(ctx, "work_min_score", 60, 1, 100),
    protect_other_work_mode = cfg_str(ctx, "protect_other_work_mode", "auto"),
    protect_other_work_score = math.floor(cfg_num(ctx, "protect_other_work_score", 0, 0, 100)),
    work_player_lv = world.player_lv or 0,
    release_mode = cfg_num(ctx, "release_mode", 0, 0, 2),
    dex_release_mode = cfg_num(ctx, "dex_release_mode", 0, 0, 2),
    protect_s_count = math.floor(cfg_num(ctx, "protect_s_count", 0, 0, 6)),
    protect_ss_count = math.floor(cfg_num(ctx, "protect_ss_count", 0, 0, 6)),
    protect_sss_count = math.floor(cfg_num(ctx, "protect_sss_count", 0, 0, 6)),
    protect_rank_group = math.floor(cfg_num(ctx, "protect_rank_group", 7, 3, 7)),
    protect_rank_group_count = math.floor(cfg_num(ctx, "protect_rank_group_count", 1, 0, 6)),
    -- 常驻锁 1 血（KeepOneHp）与大世界快捷击杀
    keep_one_hp = cfg_bool(ctx, "keep_one_hp", false),
    keep_hp_radius = cfg_num(ctx, "keep_hp_radius", 35, 5, 100),
    keep_hp_boss = cfg_bool(ctx, "keep_hp_boss", true),
    keep_hp_special_only = cfg_bool(ctx, "keep_hp_special_only", false),
    kibo_alt_kill = cfg_bool(ctx, "kibo_alt_kill", true),
    -- 刷怪（grind）配置（支持停止条件 + 双图轮刷 + 新版多选 kibo_series / kibo_elements）
    kibo_stop_mode = kibo_stop_mode,
    kibo_stop_minutes = math.floor(cfg_num(ctx, "kibo_stop_minutes", 20, 5, 240)),
    kibo_keep_flash = cfg_bool(ctx, "kibo_keep_flash", true),
    kibo_max_diff_on_special = cfg_bool(ctx, "kibo_max_diff_on_special", false),
    kibo_kill_boss = cfg_bool(ctx, "kibo_kill_boss", true),
    kibo_mute = cfg_bool(ctx, "kibo_mute", true),
    kibo_hybrid_fallback = cfg_bool(ctx, "kibo_hybrid_fallback", false),
    kibo_series_present = (ctx.setting("kibo_series", nil) ~= nil),
    kibo_series = cfg_str(ctx, "kibo_series", ""),
    kibo_series_1 = cfg_str(ctx, "kibo_series_1", "none"),
    kibo_series_2 = cfg_str(ctx, "kibo_series_2", "none"),
    kibo_series_3 = cfg_str(ctx, "kibo_series_3", "none"),
    kibo_elements_raw = ctx.setting("kibo_elements", nil),
    kibo_elems = {
      [1] = cfg_bool(ctx, "kibo_elem_1", true),
      [2] = cfg_bool(ctx, "kibo_elem_2", true),
      [3] = cfg_bool(ctx, "kibo_elem_3", true),
      [4] = cfg_bool(ctx, "kibo_elem_4", true),
      [5] = cfg_bool(ctx, "kibo_elem_5", true),
      [6] = cfg_bool(ctx, "kibo_elem_6", true),
      [7] = cfg_bool(ctx, "kibo_elem_7", true),
      [8] = cfg_bool(ctx, "kibo_elem_8", true),
      [9] = cfg_bool(ctx, "kibo_elem_9", true),
    },
    -- 快捷键（默认 F10=121 避开全局 HUD 的 F8，F6=117 速抓最近一只）
    hk_toggle = read_hotkey(ctx, "hotkey_toggle", 121),
    hk_once = read_hotkey(ctx, "hotkey_catch_once", 117),
    hk_hp = read_hotkey(ctx, "hotkey_keep_hp", 0),
  }
end

-- ---- 世界状态解析 ----
local function refresh_world(g)
  local raw = call_bridge(g, "world_state()")
  if type(raw) ~= "string" or raw == "" then
    world.valid = false
    return false
  end
  local f = {}
  for part in (raw .. "|"):gmatch("([^|]*)|") do
    f[#f + 1] = part
  end
  if #f < 9 then
    world.valid = false
    return false
  end
  world.id = tonumber(f[1]) or 0
  world.loading = (tonumber(f[2]) or 0) == 1
  world.aoi_paused = (tonumber(f[11]) or 0) == 1
  world.valid = (tonumber(f[3]) or 0) == 1 and world.id > 0 and not world.loading
  world.x = tonumber(f[4]) or 0
  world.y = tonumber(f[5]) or 0
  world.z = tonumber(f[6]) or 0
  world.uid = tonumber(f[7]) or 0
  world.cur_ball = tonumber(f[8]) or 0
  local cards = {}
  for cid_s, cnt_s in tostring(f[9] or ""):gmatch("(%d+):(%d+)") do
    cards[tonumber(cid_s)] = tonumber(cnt_s)
  end
  world.cards = cards
  world.player_lv = math.max(0, math.floor(tonumber(f[10]) or 0))
  return world.valid
end

local function route_has_non_boss(route)
  if type(route) ~= "table" then return false end
  for _, st in ipairs(route) do
    if st.kind ~= "b" then return true end
  end
  return false
end

-- 仅巡回首领（珍稀首领，可搭配周限幻兽，不含特殊奇波/补图鉴/指定奇波）时启用今日清次与冷却快刷节奏
local function is_boss_clear_tour(mode, opts)
  if mode == "boss" then return true end
  return mode == "tour" and opts ~= nil and opts.tour_boss == true
    and not opts.tour_special and not opts.tour_dex and not opts.tour_species
end

-- 仅巡回补图鉴（不含其他巡回目标）时启用不限轮数、双图补满即停节奏
local function is_dex_only_tour(mode, opts)
  if mode == "dex" then return true end
  return mode == "tour" and opts ~= nil and opts.tour_dex == true
    and not opts.tour_special and not opts.tour_boss and not opts.tour_mythical and not opts.tour_species
end

-- 当前运行是否包含首领目标（用于首领尸体快检等）
local function has_boss_in_run(mode, opts)
  if mode == "boss" then return true end
  return mode == "tour" and opts ~= nil and (opts.tour_boss == true or opts.tour_mythical == true)
end

-- 当前模式下实际生效的抓后自动放生模式（补图鉴单独读 dex_release_mode，与其他模式彻底解耦）
local function effective_release_mode(mode, opts)
  if mode == "grind" then return 0 end
  if is_dex_only_tour(mode, opts) then
    return tonumber(opts and opts.dex_release_mode) or 0
  end
  return tonumber(opts and opts.release_mode) or 0
end

-- 为附近/巡回星结/全图/补图鉴/首领模式同步「小玉自动放生（全工种动态工作保护线）」配置
local function sync_upkeep_job_policy(mode, opts, rel_mode)
  if mode == "work" then return end
  local boss_work_top = (mode == "boss" or (mode == "tour" and opts and opts.tour_boss))
    and (opts and opts.boss_catch_work_top)
  if boss_work_top
    or ((mode == "tour" or mode == "boss" or mode == "nearby" or mode == "route" or mode == "dex") and rel_mode == 1) then
    run.result_job_spec = "1,2,3,4,5,6,7,9,11"
    run.result_other_work_mode = "auto"
  else
    run.result_job_spec = ""
    run.result_other_work_mode = "auto"
  end
end

-- 确认游戏场景、坐标与 AOI 区块流式加载已完全就绪（非 loading 且非 AOI 暂停且不在传送态）
local function scene_fully_settled()
  return world.valid and (not world.loading) and (not world.aoi_paused) and (not run.tp_holding)
end

-- 批量查询当前账号未满图鉴物种（仅 dex 模式调用，返回 "ok:..." 或 "unavailable"）
local function query_dex_incomplete(g)
  if not helper_ready or not g then return "" end
  local csv = planner.world_species_csv(0)
  if csv == "" then return "" end
  return tostring(call_bridge(g, string.format("dex_incomplete_pets(%q)", csv)) or "")
end

local function refresh_scan(g, ctx, force_diag)
  local raw = call_bridge(g, "scan_monsters(256)")
  last_monsters = planner.parse_monsters(raw)
  local expected_cleared = run.active and (run.stop_throws or 0) > 0
  if ctx and ((#last_monsters == 0 and not logged_empty_scan and not expected_cleared) or force_diag) then
    logged_empty_scan = (#last_monsters == 0)
    local diag = call_bridge(g, "scan_diag()")
    if type(diag) == "string" and diag ~= "" then
      ctx.log("扫描诊断 · " .. diag)
    end
  elseif #last_monsters > 0 then
    logged_empty_scan = false
  end
  -- 写出简要扫描结果供外部查看
  if ctx and type(ctx.write_state) == "function" then
    local lines = {}
    for i = 1, math.min(40, #last_monsters) do
      local m = last_monsters[i]
      lines[#lines + 1] = string.format(
        '{"eid":%d,"pet":%d,"name":"%s","special":%d,"boss":%s,"hostile":%s,"catchable":%s,"in_dex":%s,"hp":%.0f,"max_hp":%.0f,"dist":%.1f,"x":%.1f,"y":%.1f,"z":%.1f}',
        m.eid, m.pet_id, m.name:gsub('"', ""), m.special,
        m.is_boss and "true" or "false", m.hostile ~= false and "true" or "false",
        m.catchable and "true" or "false",
        m.in_dex and "true" or "false", m.hp, m.max_hp,
        m.dist, m.x, m.y, m.z
      )
    end
    local hdr = string.format('{"schema":1,"world":%d,"player_lv":%d,"player":{"x":%.1f,"y":%.1f,"z":%.1f},"items":[',
      world.id, world.player_lv or 0, world.x, world.y, world.z)
    local payload = hdr .. table.concat(lines, ",") .. "]}"
    if payload ~= last_scan_json then
      last_scan_json = payload
      pcall(ctx.write_state, "scan.json", payload)
    end
  end
end

local function write_score_recommendation(g, ctx, opts)
  if type(ctx.write_state) ~= "function" or opts.mode ~= "work" then return end
  local level = math.max(0, math.floor(tonumber(world.player_lv) or 0))
  local max_v, min_v = 0, 0
  if level > 0 then
    max_v, min_v = planner.work_recommended_score(opts.work_jobs or opts.work_job, level)
  end
  local by_job_parts = {}
  local auto_by_job_parts = {}
  if level > 0 then
    for _, jid in ipairs(planner.WORK_JOBS) do
      local jm = planner.work_recommended_score(jid, level)
      if jm > 0 then
        by_job_parts[#by_job_parts + 1] = string.format('"%d":%d', jid, jm)
      end
      local am = planner.work_auto_min_score(jid, level)
      if am > 0 then
        auto_by_job_parts[#auto_by_job_parts + 1] = string.format('"%d":%d', jid, am)
      end
    end
  end
  local jobs_json = {}
  for i, jid in ipairs(opts.work_jobs or { opts.work_job }) do
    jobs_json[i] = tostring(jid)
  end
  local content = string.format(
    '{"schema":1,"job":%d,"jobs":[%s],"player_level":%d,"maximum":%d,"min_maximum":%d,"max_maximum":%d,"by_job":{%s},"auto_by_job":{%s}}',
    opts.work_job or 0, table.concat(jobs_json, ","), level, min_v > 0 and min_v or max_v, min_v, max_v,
    table.concat(by_job_parts, ","), table.concat(auto_by_job_parts, ","))
  if content ~= last_score_recommendation then
    last_score_recommendation = content
    pcall(ctx.write_state, "score-recommendation.json", content)
  end
  if elapsed >= next_protect_snapshot then
    next_protect_snapshot = elapsed + (run.active and PROTECT_SNAPSHOT_GAP_ACTIVE or PROTECT_SNAPSHOT_GAP_IDLE)
    local spec = planner.work_max_spec(level)
    local snap = call_bridge(g, string.format("work_protect_snapshot(%q,%d)", spec, level))
    if type(snap) == "string" and snap ~= "" and snap ~= last_work_protect_snapshot then
      last_work_protect_snapshot = snap
      pcall(ctx.write_state, "work-protect-lines.json", snap)
    end
  end
end

local MYTHICAL_WEEKLY_FILE = "mythical-weekly.txt"

local function current_week_key(g, force)
  if not helper_ready then return cached_week_key end
  if force or cached_week_key == "" or elapsed >= next_week_key_check then
    local k = call_bridge(g, "weekly_reset_key()")
    if type(k) == "string" and k ~= "" and k ~= RELOAD_SENTINEL then
      if cached_week_key ~= "" and cached_week_key ~= k then
        -- 已跨过北京时间周一 04:00 重置点：自动恢复新一周的幻域兽星结资格
        run.mythical_exhausted = false
      end
      cached_week_key = k
    end
    next_week_key_check = elapsed + 30.0
  end
  return cached_week_key
end

local function ensure_mythical_weekly_loaded(g)
  if mythical_weekly_loaded or not helper_ready then return end
  local raw = call_bridge(g, string.format("read_state_file(%q)", MYTHICAL_WEEKLY_FILE))
  if type(raw) ~= "string" or raw == RELOAD_SENTINEL then return end
  mythical_weekly_loaded = true
  for line in raw:gmatch("[^\r\n]+") do
    local uid_s, wk = line:match("^([0-9]+)\t([^\t]+)")
    if uid_s and wk and wk ~= "" then
      mythical_weekly_spent[uid_s] = wk
    end
  end
end

local function is_mythical_spent_this_week(g)
  ensure_mythical_weekly_loaded(g)
  local wk = current_week_key(g)
  local uid = tonumber(world.uid) or 0
  if uid > 0 and wk ~= "" then
    if mythical_weekly_spent[tostring(uid)] == wk then
      return true
    end
  end
  return run.mythical_exhausted == true
end

local function mark_mythical_spent_this_week(g, ctx, reason)
  ensure_mythical_weekly_loaded(g)
  local wk = current_week_key(g, true)
  local uid = tonumber(world.uid) or 0
  local uid_s = uid > 0 and tostring(uid) or ""
  local already = (uid_s ~= "" and wk ~= "" and mythical_weekly_spent[uid_s] == wk)
  run.mythical_exhausted = true
  if uid_s ~= "" and wk ~= "" then
    mythical_weekly_spent[uid_s] = wk
    if ctx and type(ctx.write_state) == "function" then
      local lines = {}
      for u, w in pairs(mythical_weekly_spent) do
        if w == wk then
          lines[#lines + 1] = string.format("%s\t%s\t%s", u, w, tostring(reason or ""))
        end
      end
      table.sort(lines)
      pcall(ctx.write_state, MYTHICAL_WEEKLY_FILE, table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""))
    end
  end
  if not already and ctx and ctx.log then
    ctx.log(string.format("幻域兽周限记录 · 本周星结次数已用尽 账号=%s 周次=%s(周一04:00重置) 原因=%s，本周后续直接击杀",
      uid_s ~= "" and uid_s or "未知", wk ~= "" and wk or "当前周", tostring(reason or "")))
  end
end

local function report(ctx, state, text)
  local key = state .. "|" .. text
  if key ~= last_report then
    last_report = key
    ctx.report(state, text)
  end
end

local function format_countdown(sec)
  sec = math.max(0, math.ceil(tonumber(sec) or 0))
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  local s = sec % 60
  if h > 0 then
    return string.format("%d小时%d分%02d秒", h, m, s)
  elseif m > 0 then
    return string.format("%d分%02d秒", m, s)
  end
  return string.format("%d秒", s)
end

local function begin_map_round(wid, route)
  if wid and wid > 0 then
    run.map_round_started[wid] = elapsed
    if route and route[1] then
      run.map_first_stop[wid] = { x = route[1].x, y = route[1].y, z = route[1].z }
    end
  end
end

local function release_mode_tag(mode, opts)
  if not opts or mode == "grind" then return nil end
  local rm = effective_release_mode(mode, opts)
  if rm == 1 then return "放生: 小玉自动" end
  if rm == 2 then return "放生: 全部" end
  return "放生: 关"
end

local function status_summary(note_override)
  local hk_msg = (kibo_hk and kibo_hk.message and kibo_hk.message ~= "") and kibo_hk.message or nil
  local function append_hk(base)
    if hk_msg then return base .. "\r\n" .. hk_msg end
    return base
  end
  local function append_rel(base, mode)
    local tag = release_mode_tag(mode, cached_opts)
    if tag and not base:find("放生:", 1, true) then
      return base .. " · " .. tag
    end
    return base
  end
  if run.active and run.mode == "grind" then
    local base = (grind_state.message and grind_state.message ~= "") and grind_state.message
      or (note_override and note_override ~= "" and note_override)
      or "一键刷怪 · 运行中"
    return append_hk(base)
  end
  if run.active then
    local note = note_override ~= nil and note_override or run.note
    if run.phase == "respawn_wait" then
      local s = "巡回中 · " .. (note ~= "" and note or "等待野怪刷新")
      if run.caught > 0 then
        s = s .. string.format(" · 已抓 %d", run.caught)
      end
      return append_hk(append_rel(s, run.mode))
    end
    if run.phase == "reload_out" or run.phase == "reload_back" then
      local s = "巡回中 · " .. (note ~= "" and note or "跨图清理显存缓存中…")
      if run.caught > 0 then
        s = s .. string.format(" · 已抓 %d", run.caught)
      end
      return append_hk(append_rel(s, run.mode))
    end
    if run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return" then
      local s = "巡回中 · " .. (note ~= "" and note or "队伍回主城复活中…")
      if run.caught > 0 then
        s = s .. string.format(" · 已抓 %d", run.caught)
      end
      return append_hk(append_rel(s, run.mode))
    end
    local parts = {}
    if #run.route > 0 then
      local cur_stop = math.max(1, math.min(run.stop_idx, #run.route))
      if is_boss_clear_tour(run.mode, cached_opts) and run.boss_clear_all then
        parts[#parts + 1] = string.format("首领清次中 · 第 %d 轮 · 站点 %d/%d", run.pass_done + 1, cur_stop, #run.route)
      elseif is_dex_only_tour(run.mode, cached_opts) then
        parts[#parts + 1] = string.format("补图鉴中 · 第 %d 轮 · 站点 %d/%d", run.pass_done + 1, cur_stop, #run.route)
      elseif run.mode == "work" and run.boss_filler_active then
        parts[#parts + 1] = string.format("轮间插空首领 · 站点 %d/%d", cur_stop, #run.route)
      else
        local cur_pass = math.min(run.pass_done + 1, math.max(1, run.max_passes))
        parts[#parts + 1] = string.format("巡回中 · 第 %d/%d 轮 · 站点 %d/%d", cur_pass, run.max_passes, cur_stop, #run.route)
      end
    else
      parts[#parts + 1] = "星结中"
    end
    if run.caught > 0 then
      parts[#parts + 1] = string.format("已抓 %d", run.caught)
    end
    if note ~= "" then
      parts[#parts + 1] = note
    end
    return append_hk(append_rel(table.concat(parts, " · "), run.mode))
  end
  local idle_mode = cached_opts and cached_opts.mode or nil
  local note = note_override ~= nil and note_override or run.note
  if note ~= "" then
    return append_hk(append_rel(note, idle_mode))
  end
  if hk_msg then return hk_msg end
  return append_rel("大世界已就绪", idle_mode)
end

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
    shiny_prismatic = opts.shiny_prismatic,
    fallback_hand_card = opts.fallback_hand_card,
    cur_ball = world.cur_ball or 0,
  }
  return {
    pet_ids = pet_ids,
    elements = elements,
    any_elem = any_elem,
    hybrid = opts.kibo_hybrid_fallback == true or nil,
    keep_flash = opts.kibo_keep_flash ~= false,
    max_diff_on_special = opts.kibo_max_diff_on_special == true,
    dual_map = opts.dual_map == true,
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
      local cname = card_names[tonumber(lc.card_id) or 0]
      local card_txt = cname and (cname .. "星结卡") or "星结卡"
      results.event(nil, "caught", eid_str, disp_name, lc.card_id, nil, label)
      results.event(nil, "event", "", "", nil, nil, string.format("%s已星结（%s）", disp_name, card_txt))
      if ctx then results.flush(ctx) end
    end,
    on_need_card = function()
      local cur_opts = cached_opts or opts
      if not cur_opts or not cur_opts.auto_craft then return end
      if (elapsed - last_grind_craft_at) < 8.0 then return end
      last_grind_craft_at = elapsed
      local order = planner.effective_card_order(cur_opts.special_card_priority, cur_opts.special_ball, true)
      local cid = 0
      for _, id in ipairs(order) do
        if id ~= 1000091 then cid = id; break end
      end
      if cid > 0 and helper_ready then
        local res = call_bridge(g, string.format("craft_card(%d,%d)", cid, cur_opts.craft_target))
        if ctx and ctx.log and type(res) == "string" and res:match("^made:") then
          ctx.log("一键刷怪 · 触发自动制卡补给 卡=" .. (card_names[cid] or tostring(cid)) .. " 结果=" .. res)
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
  if was_active and not was_grind and helper_ready and (run.release_mode_snapshot > 0 or (run.result_job_spec and run.result_job_spec ~= "") or (run.result_job or 0) > 0) then
    local pending = tonumber(call_bridge(g, "upkeep_pending_count()")) or 0
    if pending > 0 then
      run.upkeep_drain_until = elapsed + UPKEEP_DRAIN_SEC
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
  run.uncatchable_wait = {}
  run.approach_tries = {}
  run.approach_target_uuid = nil
  run.current_target = nil
  tp_recover_until = 0
  if reason and reason ~= "" then
    run.note = reason
  end
  if was_active and not was_grind and tp_since_cleanup >= 3 then
    maybe_cleanup_assets(g, ctx, true)
  end
end

local WORLD_NAMES = { [100] = "新芽山谷", [101] = "弗利斯城邦", [200] = "夏露露村" }

local function world_display_name(wid)
  return WORLD_NAMES[wid] or string.format("当前场景(地图%d)", wid or 0)
end

local function format_no_route_note(opts, after_transfer)
  local cur_name = after_transfer and "切换地图后" or world_display_name(world.id)
  if run.mode == "work" then
    local label = planner.format_work_thresholds_label(
      run.result_jobs, run.result_thresholds, opts.work_score_mode ~= "manual")
    if label == "" then label = run.result_threshold_spec or "" end
    local avail = {}
    for _, wid in ipairs({ 100, 101 }) do
      if wid ~= world.id then
        local probe = {}
        for k, v in pairs(opts) do probe[k] = v end
        probe.work_player_lv = world.player_lv or 0
        if #planner.build_route(wid, "work", 0, 0, 0, probe) > 0 then
          avail[#avail + 1] = WORLD_NAMES[wid]
        end
      end
    end
    local hint = ""
    if #avail > 0 then
      hint = "，请手动前往" .. table.concat(avail, "或")
    end
    if label ~= "" then
      return string.format("%s没有符合「%s」的工作奇波点位（星识Lv.%d）%s",
        cur_name, label, world.player_lv or 0, hint)
    end
    return cur_name .. "未找到符合条件的工作奇波点位" .. hint
  end
  if not WORLD_NAMES[world.id] and not after_transfer then
    return cur_name .. "未找到匹配点位，请先前往新芽山谷或弗利斯城邦"
  end
  return after_transfer and "切换地图后未找到匹配点位" or (cur_name .. "未找到匹配点位")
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
    run.grind_started_at = elapsed
    run.grind_stop_mode = opts.kibo_stop_mode or "loop"
    run.grind_stop_sec = math.max(60, (tonumber(opts.kibo_stop_minutes) or 20) * 60)
    run.grind_saw_activity = false
    grind_lock_check_at = elapsed + 1.0
    local gopts = build_grind_options(g, ctx, opts)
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
  local rel_mode = effective_release_mode(mode, opts)
  run.result_job = mode == "work" and opts.work_job or 0
  run.result_jobs = mode == "work" and (opts.work_jobs or { opts.work_job }) or {}
  run.result_job_spec = mode == "work" and (opts.work_job_spec or tostring(opts.work_job)) or ""
  run.result_thresholds = thresholds
  run.result_threshold_spec = threshold_spec
  run.result_threshold = first_threshold
  run.result_other_work_mode = (mode == "work") and opts.protect_other_work_mode or "auto"
  run.result_other_work_threshold = opts.protect_other_work_score > 0 and opts.protect_other_work_score or first_threshold
  sync_upkeep_job_policy(mode, opts, rel_mode)
  run.release_mode_snapshot = rel_mode
  run.upkeep_drain_until = 0
  local boss_clear_mode = is_boss_clear_tour(mode, opts)
  local dex_only_mode = is_dex_only_tour(mode, opts)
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
  run.target_tries = {}
  run.target_cooldown_until = {}
  run.work_refresh_next = 0
  run.press_tries = {}
  run.press_zero_streak = {}
  run.press_started = {}
  run.press_last_hp = {}
  run.press_last_progress = {}
  run.mythical_exhausted = is_mythical_spent_this_week(g)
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
  tps_since_reload = 0
  next_vram_check = elapsed + VRAM_CHECK_GAP
  vram_baseline_mb = 0
  vram_baseline_ready_at = elapsed + 6.0

  if run.once_mode or run.mode == "nearby" then
    run.route = {}
    run.stop_idx = 0
    run.phase = "work"
    run.stop_until = elapsed + 999999
    return true
  end

  local live_boss = call_bridge(g, "boss_live_points()") or ""
  local need_dex = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
  local dex_incomplete = need_dex and query_dex_incomplete(g) or ""
  local has_dex_data = false
  if need_dex then
    local dex_cnt = 0
    has_dex_data, _, dex_cnt = planner.parse_dex_incomplete(dex_incomplete)
    if has_dex_data and ctx and ctx.log then
      ctx.log(string.format("补图鉴规划 · 当前未满图鉴物种=%d 地图=%d", dex_cnt, world.id))
    end
  end
  opts.work_player_lv = world.player_lv or 0
  run.route = planner.build_route(world.id, run.mode, world.x, world.y, world.z, opts, live_boss, dex_incomplete)
  if #run.route == 0 then
    if is_boss_clear_tour(run.mode, opts) then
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
              run.map_wait_deadline = elapsed + 45.0
              run.wait_until = elapsed + 2.0
              run.boss_last_switch_at = elapsed
              run.note = string.format("%s目标首领均在冷却，先切换至%s…",
                world_display_name(world.id), world_display_name(next_city))
              return true
            end
          end
        end
        local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
        run.phase = "respawn_wait"
        run.boss_wait_target_t = elapsed + cd
        run.boss_wait_poll_at = elapsed + 5.0
        run.boss_wait_deadline = elapsed + math.max(95, cd + 40)
        run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
          format_countdown(cd), summary.total_bosses_left, summary.total_remain)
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
        run.map_wait_deadline = elapsed + 45.0
        run.wait_until = elapsed + 2.0
        run.note = string.format("%s没有符合条件的点位，正在自动传送至%s…",
          world_display_name(world.id), world_display_name(next_city))
        return true
      end
      transfer_err = string.format("（自动跨图失败：%s）", tostring(tr or "nil"))
    end
    run.active = false
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
    if is_dex_only_tour(run.mode, opts) and has_dex_data then
      run.note = "大世界奇波图鉴已全部补满（无需巡回）" .. transfer_err
      results.finish("completed", run.note)
    elseif is_boss_clear_tour(run.mode, opts) and run.boss_summary and run.boss_summary.has_live_data and run.boss_summary.total_bosses_left == 0 then
      run.note = string.format("目标首领今日挑战次数已全部清完（%s）%s", world_display_name(world.id), transfer_err)
      results.finish("completed", run.note)
    else
      run.note = format_no_route_note(opts, false) .. transfer_err
      results.finish("stopped", run.note)
    end
    return false
  end
  if run.mode == "work" then
    local all_route_init = run.route
    local all_count = #all_route_init
    local ready = query_work_ready(g, world.id, all_route_init)
    local ready_route = planner.filter_work_route(all_route_init, ready)
    if #ready_route == 0 then
      run.phase = "respawn_wait"
      run.work_refresh_next = elapsed + WORK_REFRESH_QUERY_GAP
      run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", all_count, WORK_REFRESH_QUERY_GAP)
      if ctx and ctx.log then
        ctx.log(string.format("工作奇波刷新查询 · 地图=%d 当前无已刷新点位（0/%d），进入等待查询", world.id, all_count))
      end
      return true
    end
    local boss_only_filler = (active_daily.id == "") and route_has_non_boss(all_route_init) and (not route_has_non_boss(ready_route))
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
    begin_map_round(world.id, run.route)
  else
    run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #run.route)
  end
  return true
end

local function tp_to_special(g, ctx)
  refresh_scan(g, ctx, true)
  local target = nil
  for _, m in ipairs(last_monsters) do
    if m.special > 0 then target = m; break end
  end
  if not target then
    for _, m in ipairs(last_monsters) do
      local mythical_spent = m.is_boss and planner.is_mythical_boss(m.pet_id) and m.mythical_catch_avail == false
      if not m.in_dex and m.table_catchable ~= false and not mythical_spent then target = m; break end
    end
  end
  if not target then
    run.note = string.format("已扫描附近 %d 只：暂无特殊或未图鉴奇波", #last_monsters)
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
  local card_label = card_names[craft_id] and (card_names[craft_id] .. "卡") or ("卡" .. tostring(craft_id))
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
  local mem = read_memory_stats(g)
  local mem_tag = (mem and mem.gfx_mb > 0) and string.format("（当前%s %.1fGB）", format_mem_source(mem.source), mem.gfx_mb / 1024.0) or ""
  if res == "started" then
    tp_since_cleanup = 0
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
  if not force_check and elapsed < next_vram_check then return false end
  next_vram_check = elapsed + VRAM_CHECK_GAP

  local mem = read_memory_stats(g)
  if not mem or mem.gfx_mb <= 0 then return false end
  if vram_baseline_mb <= 0 and elapsed >= vram_baseline_ready_at then
    vram_baseline_mb = mem.gfx_mb
  end
  if tps_since_reload < VRAM_RELOAD_MIN_TPS then return false end
  if (elapsed - last_map_reload_at) < VRAM_RELOAD_COOLDOWN then return false end

  local thresh_mb, is_manual = resolve_vram_threshold_mb(mem, opts)
  if mem.gfx_mb < thresh_mb then return false end
  -- 自动模式下要求较基线至少增长 512MB，避免高画质常驻占满时无意义反复切图
  if not is_manual and vram_baseline_mb > 0 and (mem.gfx_mb - vram_baseline_mb) < VRAM_RELOAD_MIN_GROWTH_MB then
    return false
  end

  local transit = tonumber(call_bridge(g, string.format("pick_reload_city(%d)", world.id))) or 0
  if transit <= 0 or transit == world.id then return false end

  pcall(call_bridge, g, "clear_hp_locks()")
  local res = call_bridge(g, string.format("transfer_map(%d)", transit))
  if res ~= "ok" then
    last_map_reload_at = elapsed - VRAM_RELOAD_COOLDOWN + 120.0
    ctx.log(string.format("显存自动回收 · 跨图发起失败 目标地图=%d 原因=%s（2 分钟后重试）", transit, tostring(res)))
    return false
  end

  local label = format_mem_source(mem.source)
  run.reload = {
    origin_world = world.id,
    transit_world = transit,
    resume_phase = resume_phase or "travel",
    before_mb = mem.gfx_mb,
    threshold_mb = thresh_mb,
    source = mem.source,
    started = elapsed,
    deadline = elapsed + VRAM_RELOAD_OUT_TIMEOUT,
    arrived_at = 0,
    retried_back = false,
  }
  run.phase = "reload_out"
  run.note = string.format("%s较高(%.1fGB)，正在切往%s清理缓存…", label, mem.gfx_mb / 1024.0, world_display_name(transit))
  ctx.log(string.format("显存自动回收 · 触发跨图清缓存 %s=%.0fMB >= 阈值%.0fMB（基线%.0fMB 引擎保留%.0fMB） %s(%d)→%s(%d) 暂存进度=第%d轮 站点%d/%d",
    label, mem.gfx_mb, thresh_mb, vram_baseline_mb, mem.unity_res_mb,
    world_display_name(world.id), world.id, world_display_name(transit), transit,
    run.pass_done + 1, math.max(1, run.stop_idx), #run.route))
  return true
end

-- ---- 队伍角色阵亡自动回主城复活 ----
local function read_party_health(g)
  local raw = call_bridge(g, "party_health()")
  if type(raw) ~= "string" or raw == "" then
    return { known = false, total = 0, dead = 0, alive = 0 }
  end
  local t_s, d_s, a_s = raw:match("^(%d+)|(%d+)|(%d+)$")
  local total = tonumber(t_s) or 0
  local dead = tonumber(d_s) or 0
  local alive = tonumber(a_s) or 0
  return { known = total > 0, total = total, dead = dead, alive = alive }
end

local function maybe_start_party_revive(g, ctx, opts)
  if not run.active or run.revive then return false end
  if run.phase == "reload_out" or run.phase == "reload_back"
    or run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return"
    or run.phase == "map_wait" then
    return false
  end
  if not world.valid or world.loading or world.aoi_paused then return false end
  if elapsed < (run.revive_cooldown_until or 0) then return false end
  if elapsed < (run.next_revive_check or 0) then return false end
  run.next_revive_check = elapsed + REVIVE_CHECK_GAP

  local h = read_party_health(g)
  if not h.known or h.dead <= 0 then return false end

  pcall(call_bridge, g, "tp_cancel()")
  pcall(call_bridge, g, "catch_stop()")
  run.tp_holding = false
  run.current_target = nil
  run.approach_target_uuid = nil

  local revive_wid = tonumber(call_bridge(g, string.format("pick_revive_city(%d)", world.id))) or 0
  if revive_wid <= 0 then
    stop_run(g, string.format("检测到队伍角色阵亡(%d/%d)，但未找到可用复活传送点，已自动停止", h.dead, h.total), opts.keep_one_hp, ctx)
    return true
  end
  local res = call_bridge(g, string.format("transfer_map(%d)", revive_wid))
  if res ~= "ok" then
    stop_run(g, string.format("检测到队伍角色阵亡(%d/%d)，前往%s复活失败(%s)，已自动停止",
      h.dead, h.total, world_display_name(revive_wid), tostring(res)), opts.keep_one_hp, ctx)
    return true
  end

  local resume_phase = (run.mode == "nearby" or run.once_mode) and "work" or "travel"
  run.revive = {
    origin_world = world.id,
    origin_x = world.x,
    origin_y = world.y,
    origin_z = world.z,
    revive_world = revive_wid,
    same_map = (revive_wid == world.id),
    resume_phase = resume_phase,
    started = elapsed,
    deadline = elapsed + REVIVE_OUT_TIMEOUT,
    arrived_at = 0,
    back_started = 0,
    retried_back = false,
    dead = h.dead,
    total = h.total,
  }
  run.phase = "revive_out"
  local dest_label = (revive_wid == world.id)
    and (world_display_name(revive_wid) .. "主城传送点")
    or world_display_name(revive_wid)
  run.note = string.format("队伍角色阵亡(%d/%d)，正在前往%s复活…", h.dead, h.total, dest_label)
  ctx.log(string.format("队伍自动复活 · 检测到角色阵亡(%d/%d) 模式=%s 地图=%s(%d)→%s(%d)",
    h.dead, h.total, tostring(run.mode), world_display_name(world.id), world.id,
    dest_label, revive_wid))
  return true
end

local function finish_party_revive(g, ctx, rv)
  local resume = (rv and rv.resume_phase) or "travel"
  run.revive = nil
  run.revive_cooldown_until = elapsed + REVIVE_COOLDOWN
  run.next_revive_check = elapsed + REVIVE_CHECK_GAP
  if resume == "work" and rv and rv.origin_x and rv.origin_y and rv.origin_z
    and (rv.origin_x * rv.origin_x + rv.origin_y * rv.origin_y + rv.origin_z * rv.origin_z) > 1.0 then
    local res = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,8.0)", rv.origin_x, rv.origin_y, rv.origin_z))
    if res == "ok" then
      run.tp_holding = true
      run.phase = "revive_return"
      run.note = "全队已复活，正在返回阵亡前位置…"
      ctx.log(string.format("队伍自动复活 · 全队已复活，正在返回阵亡前坐标=(%.2f,%.2f,%.2f)",
        rv.origin_x, rv.origin_y, rv.origin_z))
      return
    end
  end
  run.phase = resume
  run.note = string.format("已返回%s，继续巡回", world_display_name(rv and rv.origin_world or world.id))
  ctx.log(string.format("队伍自动复活 · 全队已在%s复活，恢复%s（第%d轮 站点%d/%d）",
    world_display_name(rv and rv.origin_world or world.id), tostring(run.mode),
    run.pass_done + 1, math.max(1, run.stop_idx), #run.route))
end

-- ---- 巡回主状态机 ----
local function step_run(g, ctx, opts)
  if not run.active then return end
  if opts.catch_limit > 0 and run.caught >= opts.catch_limit then
    stop_run(g, string.format("已达捕捉上限(%d只)，自动停止", run.caught), opts.keep_one_hp, ctx)
    return
  end

  -- 队伍阵亡自动回主城复活：阶段 1 切往主城/复活点并确认全队复活
  if run.phase == "revive_out" then
    local rv = run.revive
    if not rv then run.phase = "travel"; return end
    local arrived = false
    if rv.same_map then
      arrived = world.valid and not world.loading and (elapsed - rv.started) >= 1.5
    else
      arrived = world.id == rv.revive_world and world.valid and not world.loading
    end
    if arrived then
      if rv.arrived_at == 0 then
        rv.arrived_at = elapsed
        run.note = string.format("已抵达%s，等待全队复活回血…", world_display_name(rv.revive_world))
      end
      local h = read_party_health(g)
      if h.known and h.dead == 0 and h.alive > 0 then
        if (elapsed - rv.arrived_at) < REVIVE_OUT_SETTLE then
          run.note = string.format("全队已在%s复活，准备返回%s…",
            world_display_name(rv.revive_world), world_display_name(rv.origin_world))
          return
        end
        if rv.same_map then
          finish_party_revive(g, ctx, rv)
          return
        end
        local back_res = call_bridge(g, string.format("transfer_map(%d)", rv.origin_world))
        if back_res == "ok" then
          run.phase = "revive_back"
          rv.arrived_at = 0
          rv.back_started = elapsed
          rv.deadline = elapsed + REVIVE_BACK_TIMEOUT
          rv.retried_back = false
          run.note = string.format("全队已复活，正在返回%s继续巡回…", world_display_name(rv.origin_world))
          ctx.log(string.format("队伍自动复活 · 全队已在%s复活，正在返回%s(%d)",
            world_display_name(rv.revive_world), world_display_name(rv.origin_world), rv.origin_world))
        elseif elapsed >= rv.deadline then
          stop_run(g, "回主城复活后返回原地图失败：" .. tostring(back_res), opts.keep_one_hp, ctx)
        end
        return
      end
      if (elapsed - rv.arrived_at) >= REVIVE_HEAL_TIMEOUT then
        stop_run(g, string.format("在%s等待复活超时（仍有角色阵亡），已自动停止",
          world_display_name(rv.revive_world)), opts.keep_one_hp, ctx)
      end
      return
    end
    if elapsed >= rv.deadline then
      stop_run(g, string.format("前往%s复活超时，已自动停止", world_display_name(rv.revive_world)), opts.keep_one_hp, ctx)
    end
    return
  end

  -- 队伍阵亡自动回主城复活：阶段 2 返回原地图并恢复当前站点/模式
  if run.phase == "revive_back" then
    local rv = run.revive
    if not rv then run.phase = "travel"; return end
    if world.id == rv.origin_world and world.valid and not world.loading then
      if rv.arrived_at == 0 then
        rv.arrived_at = elapsed
        run.note = string.format("已返回%s，等待场景稳定…", world_display_name(rv.origin_world))
      end
      if (elapsed - rv.arrived_at) < REVIVE_BACK_SETTLE then return end
      finish_party_revive(g, ctx, rv)
      return
    end
    local back_elapsed = elapsed - (rv.back_started or rv.started or elapsed)
    if not rv.retried_back and back_elapsed >= REVIVE_BACK_RETRY and world.valid and not world.loading then
      rv.retried_back = true
      ctx.log(string.format("队伍自动复活 · 返回原地图(%d)等待较久，重试一次跨图请求", rv.origin_world))
      pcall(call_bridge, g, string.format("transfer_map(%d)", rv.origin_world))
    elseif elapsed >= rv.deadline then
      stop_run(g, string.format("复活后返回%s超时，已自动停止", world_display_name(rv.origin_world)), opts.keep_one_hp, ctx)
    end
    return
  end

  -- 高显存跨图清缓存：阶段 1 切往中转大世界
  if run.phase == "reload_out" then
    local rl = run.reload
    if not rl then run.phase = "travel"; return end
    if world.id == rl.transit_world and world.valid and not world.loading then
      if rl.arrived_at == 0 then
        rl.arrived_at = elapsed
        pcall(call_bridge, g, "cleanup_assets(true)")
        run.note = string.format("已切入%s释放缓存，即将返回%s…",
          world_display_name(rl.transit_world), world_display_name(rl.origin_world))
      end
      if (elapsed - rl.arrived_at) < 2.5 then return end
      local back_res = call_bridge(g, string.format("transfer_map(%d)", rl.origin_world))
      if back_res == "ok" then
        run.phase = "reload_back"
        rl.arrived_at = 0
        rl.back_started = elapsed
        rl.deadline = elapsed + VRAM_RELOAD_BACK_TIMEOUT
        run.note = string.format("缓存已释放，正在返回%s继续巡回…", world_display_name(rl.origin_world))
      elseif elapsed >= rl.deadline then
        stop_run(g, "跨图清显存后返回原地图失败：" .. tostring(back_res), opts.keep_one_hp, ctx)
      end
      return
    end
    if elapsed >= rl.deadline then
      -- 未切出原地图时直接放弃本次清理并恢复原巡回进度，避免卡死
      last_map_reload_at = elapsed - VRAM_RELOAD_COOLDOWN + 180.0
      local resume = rl.resume_phase or "travel"
      run.reload = nil
      run.phase = resume
      run.note = "跨图清理超时，已恢复当前地图巡回"
      ctx.log("显存自动回收 · 切往中转大世界超时，已恢复原地图继续巡回（3 分钟后重试）")
    end
    return
  end

  -- 高显存跨图清缓存：阶段 2 返回原大世界并无缝续刷
  if run.phase == "reload_back" then
    local rl = run.reload
    if not rl then run.phase = "travel"; return end
    if world.id == rl.origin_world and world.valid and not world.loading then
      if rl.arrived_at == 0 then
        rl.arrived_at = elapsed
        run.note = string.format("已返回%s，准备继续第 %d 轮站点 %d/%d…",
          world_display_name(rl.origin_world), run.pass_done + 1, math.max(1, run.stop_idx), #run.route)
      end
      if (elapsed - rl.arrived_at) < 2.0 then return end
      local after = read_memory_stats(g)
      local after_mb = after and after.gfx_mb or 0
      local freed_mb = math.max(0, rl.before_mb - after_mb)
      local label = format_mem_source(after and after.source or rl.source)
      if after_mb > 0 then
        vram_baseline_mb = after_mb
      end
      vram_baseline_ready_at = elapsed + 6.0
      last_map_reload_at = elapsed
      next_vram_check = elapsed + VRAM_CHECK_GAP
      tp_since_cleanup = 0
      tps_since_reload = 0
      local resume = rl.resume_phase or "travel"
      run.reload = nil
      run.phase = resume
      run.note = string.format("缓存清理完成（%s %.1f→%.1fGB），继续巡回",
        label, rl.before_mb / 1024.0, after_mb / 1024.0)
      ctx.log(string.format("显存自动回收 · 跨图重载完成 地图=%d↔%d %s=%.0fMB→%.0fMB（释放%.0fMB） 继续第%d/%d轮 站点%d/%d",
        rl.origin_world, rl.transit_world, label, rl.before_mb, after_mb, freed_mb,
        run.pass_done + 1, run.max_passes, math.max(1, run.stop_idx), #run.route))
      return
    end
    local back_elapsed = elapsed - (rl.back_started or rl.started or elapsed)
    if not rl.retried_back and back_elapsed >= VRAM_RELOAD_BACK_RETRY and world.valid and not world.loading then
      rl.retried_back = true
      ctx.log(string.format("显存自动回收 · 返回原地图(%d)等待较久，重试一次跨图请求", rl.origin_world))
      pcall(call_bridge, g, string.format("transfer_map(%d)", rl.origin_world))
    elseif elapsed >= rl.deadline then
      stop_run(g, "跨图清显存返回原地图超时，已自动停止", opts.keep_one_hp, ctx)
    end
    return
  end

  -- 全模式队伍存活守卫：任意角色阵亡即立刻前往主城复活后再返回继续（覆盖附近/补图鉴/全图/首领巡回/工作奇波）
  if maybe_start_party_revive(g, ctx, opts) then
    return
  end

  -- 轮间等待野怪刷新（首领巡回按首领 1 分钟实机刷新节奏轮询；其他模式按普通野怪刷新周期倒计时）
  if run.phase == "respawn_wait" then
    if world.loading or not world.valid then return end
    -- 工作奇波：不按时间倒计时，定时查询当前地图工作点位的服务器刷新状态，只去已刷新的点位
    if run.mode == "work" then
      if elapsed < (run.work_refresh_next or 0) then return end
      run.work_refresh_next = elapsed + WORK_REFRESH_QUERY_GAP
      opts.work_player_lv = world.player_lv or 0
      local anchor = run.map_first_stop[world.id]
      local bx, by, bz = world.x, world.y, world.z
      if anchor then bx, by, bz = anchor.x, anchor.y, anchor.z end
      local live_boss = call_bridge(g, "boss_live_points()") or ""
      local all_route = planner.build_route(world.id, "work", bx, by, bz, opts, live_boss)
      if #all_route == 0 then
        stop_run(g, format_no_route_note(opts, false), opts.keep_one_hp, ctx)
        return
      end
      local ready = query_work_ready(g, world.id, all_route)
      local ready_route = planner.filter_work_route(all_route, ready)
      local total = #all_route
      local pass_total = math.max(1, run.max_passes or 1)
      if #ready_route > 0 then
        local boss_only_filler = (active_daily.id == "") and route_has_non_boss(all_route) and (not route_has_non_boss(ready_route))
        run.boss_filler_active = boss_only_filler
        run.route = ready_route
        run.target_tries = {}
        run.press_tries = {}
        run.press_zero_streak = {}
        run.press_started = {}
        run.press_last_hp = {}
        run.press_last_progress = {}
        run.killed_uuids = {}
        run.stop_idx = 1
        run.phase = "travel"
        if boss_only_filler then
          run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #ready_route)
          ctx.log(string.format("工作奇波轮间插空 · 地图=%d 仅首领刷新（%d/%d），顺手抓捕（不计入轮数，已完成 %d/%d 轮）",
            world.id, #ready_route, total, run.pass_done, pass_total))
        else
          local next_pass = math.min(run.pass_done + 1, pass_total)
          ctx.log(string.format("工作奇波刷新查询 · 地图=%d 已刷新 %d/%d 个点位，开始第 %d/%d 轮",
            world.id, #ready_route, total, next_pass, pass_total))
          run.note = ""
          begin_map_round(world.id, run.route)
        end
        return
      end
      run.route = all_route
      run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", total, WORK_REFRESH_QUERY_GAP)
      return
    end
    if is_boss_clear_tour(run.mode, opts) then
      local remain = math.max(0, (run.boss_wait_target_t or elapsed) - elapsed)
      if run.boss_summary then
        run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
          format_countdown(remain), run.boss_summary.total_bosses_left or 0, run.boss_summary.total_remain or 0)
      else
        run.note = string.format("等待首领刷新（约剩 %s）", format_countdown(remain))
      end
      if elapsed < (run.boss_wait_poll_at or 0) then return end
      run.boss_wait_poll_at = elapsed + 5.0
      local live_boss = call_bridge(g, "boss_live_points()") or ""
      local summary = planner.boss_route_summary(world.id, opts, live_boss)
      run.boss_summary = summary
      local anchor = run.map_first_stop[world.id]
      local sx, sy, sz = world.x, world.y, world.z
      if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
      local new_route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss)
      if #new_route > 0 then
        ctx.log(string.format("首领刷新就绪 · 地图=%d 可刷站点=%d 本图余=%d只/%d次 开始第 %d 轮",
          world.id, #new_route, summary.total_bosses_left, summary.total_remain, run.pass_done + 1))
        run.route = new_route
        run.target_tries = {}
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
        run.killed_uuids = {}
        run.stop_idx = 1
        run.phase = "travel"
        run.note = ""
        begin_map_round(world.id, run.route)
        return
      end
      if summary.cooling_count > 0 and elapsed < (run.boss_wait_deadline or 0) then
        if summary.min_cooldown and summary.min_cooldown > 0 then
          run.boss_wait_target_t = elapsed + summary.min_cooldown
          local want_dl = elapsed + math.max(95, summary.min_cooldown + 40)
          if want_dl > (run.boss_wait_deadline or 0) then
            run.boss_wait_deadline = want_dl
          end
        end
        return
      end
      -- 本图首领今日次数已清完（或等待超时未刷出）
      if summary.cooling_count == 0 then
        run.boss_worlds_done[world.id] = true
      end
      if opts.dual_map and (world.id == 100 or world.id == 101) then
        local next_city = (world.id == 100) and 101 or 100
        if not run.boss_worlds_done[next_city] then
          local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
          if tr == "ok" then
            run.phase = "map_wait"
            run.map_wait_target = next_city
            run.map_wait_arrived = 0
            run.map_wait_deadline = elapsed + 45.0
            run.wait_until = elapsed + 2.0
            run.boss_last_switch_at = elapsed
            run.note = string.format("%s目标首领暂无可刷，正在切换至%s…",
              world_display_name(world.id), world_display_name(next_city))
            return
          end
        end
      end
      stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
      return
    end
    local wait_sec = opts.respawn_wait_sec or 0
    local target_t = (run.respawn_base or elapsed) + wait_sec
    local remain = target_t - elapsed
    local unlimited_pass = is_dex_only_tour(run.mode, opts)
    local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
    local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
    local need_dex_wait = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
    if remain > 0 then
      -- 等待普通野怪刷新期间，每隔 5 秒检查链路中今日未满 5 次且已刷新的首领，优先插空清掉
      if remain >= 15 and elapsed >= (run.filler_poll_at or 0) then
        run.filler_poll_at = elapsed + 5.0
        local live_boss = call_bridge(g, "boss_live_points()") or ""
        local dex_incomplete = need_dex_wait and query_dex_incomplete(g) or ""
        opts.work_player_lv = world.player_lv or 0
        local boss_stops = planner.build_boss_subroute(world.id, run.mode, world.x, world.y, world.z, opts, live_boss, dex_incomplete)
        if #boss_stops > 0 then
          run.boss_filler_active = true
          run.route = boss_stops
          run.target_tries = {}
          run.press_tries = {}
          run.press_zero_streak = {}
          run.press_started = {}
          run.press_last_hp = {}
          run.press_last_progress = {}
          run.killed_uuids = {}
          run.stop_idx = 1
          run.phase = "travel"
          run.note = string.format("轮间插空清首领（%d 只）· 野怪剩 %s", #boss_stops, format_countdown(remain))
          ctx.log(string.format("轮间清首领 · 距%s野怪刷新剩 %s，检测到 %d 只可刷首领，优先插空清理",
            pass_tag, format_countdown(remain), #boss_stops))
          return
        end
      end
      run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", format_countdown(remain), pass_tag)
      return
    end
    ctx.log(string.format("巡回等待刷新 · 倒计时结束，开始%s 地图=%d", pass_tag, world.id))
    local live_boss = call_bridge(g, "boss_live_points()") or ""
    local dex_incomplete = need_dex_wait and query_dex_incomplete(g) or ""
    local has_dex_data = false
    if need_dex_wait then has_dex_data = planner.parse_dex_incomplete(dex_incomplete) end
    opts.work_player_lv = world.player_lv or 0
    local anchor = run.map_first_stop[world.id]
    local sx, sy, sz = world.x, world.y, world.z
    if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
    run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
    if #run.route == 0 then
      if is_dex_only_tour(run.mode, opts) and has_dex_data then
        stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
      else
        stop_run(g, "刷新等待结束后当前地图未找到匹配点位", opts.keep_one_hp, ctx)
      end
      return
    end
    run.target_tries = {}
    run.press_tries = {}
    run.press_zero_streak = {}
    run.press_started = {}
    run.press_last_hp = {}
    run.press_last_progress = {}
    run.killed_uuids = {}
    run.stop_idx = 1
    run.phase = "travel"
    run.note = ""
    begin_map_round(world.id, run.route)
    return
  end

  -- 跨图加载等待
  if run.phase == "map_wait" then
    if world.loading or not world.valid then return end
    local target_wid = run.map_wait_target or 0
    if target_wid > 0 then
      if world.id ~= target_wid then
        if (run.map_wait_deadline or 0) > 0 and elapsed >= run.map_wait_deadline then
          stop_run(g, string.format("自动传送至%s超时，请手动切换地图后重试", world_display_name(target_wid)),
            opts.keep_one_hp, ctx)
        end
        return
      end
      if (run.map_wait_arrived or 0) <= 0 then
        run.map_wait_arrived = elapsed
        run.note = string.format("已抵达%s，等待场景稳定…", world_display_name(target_wid))
        return
      end
      if elapsed - run.map_wait_arrived < 2.0 then return end
      run.map_wait_target = 0
      run.map_wait_arrived = 0
      run.map_wait_deadline = 0
    elseif elapsed < run.wait_until then
      return
    end
    if run.mode ~= "work" and not is_boss_clear_tour(run.mode, opts) then
      local wait_sec = opts.respawn_wait_sec or 0
      local prev_start = run.map_round_started[world.id]
      if prev_start and wait_sec > 0 and (prev_start + wait_sec) > elapsed then
        local remain = (prev_start + wait_sec) - elapsed
        local unlimited_pass = is_dex_only_tour(run.mode, opts)
        local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
        local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
        run.respawn_base = prev_start
        run.phase = "respawn_wait"
        run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", format_countdown(remain), pass_tag)
        ctx.log(string.format("巡回等待刷新 · 跨图切回地图=%d 距上次开刷=%.0fs 需等待=%s 准备%s",
          world.id, elapsed - prev_start, format_countdown(remain), pass_tag))
        return
      end
    end
    local live_boss = call_bridge(g, "boss_live_points()") or ""
    local need_dex_map = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
    local dex_incomplete = need_dex_map and query_dex_incomplete(g) or ""
    local has_dex_data = false
    if need_dex_map then has_dex_data = planner.parse_dex_incomplete(dex_incomplete) end
    opts.work_player_lv = world.player_lv or 0
    local anchor = run.map_first_stop[world.id]
    local sx, sy, sz = world.x, world.y, world.z
    if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
    run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
    if #run.route == 0 then
      if is_dex_only_tour(run.mode, opts) and has_dex_data then
        stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
        return
      end
      if is_boss_clear_tour(run.mode, opts) then
        local summary = planner.boss_route_summary(world.id, opts, live_boss)
        run.boss_summary = summary
        if summary.cooling_count > 0 then
          local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
          run.phase = "respawn_wait"
          run.boss_wait_target_t = elapsed + cd
          run.boss_wait_poll_at = elapsed + 5.0
          run.boss_wait_deadline = elapsed + math.max(95, cd + 40)
          run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
            format_countdown(cd), summary.total_bosses_left, summary.total_remain)
          return
        end
        run.boss_worlds_done[world.id] = true
        -- 若另一张图还没清完且开了双图轮替，允许切回去继续清冷却中的首领
        if opts.dual_map and (world.id == 100 or world.id == 101) then
          local other_city = (world.id == 100) and 101 or 100
          if not run.boss_worlds_done[other_city] and (elapsed - (run.boss_last_switch_at or 0)) >= 20.0 then
            local tr = call_bridge(g, string.format("transfer_map(%d)", other_city))
            if tr == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = other_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = elapsed + 45.0
              run.wait_until = elapsed + 2.0
              run.boss_last_switch_at = elapsed
              run.note = string.format("%s目标首领次数已清完，返回%s继续清次…",
                world_display_name(world.id), world_display_name(other_city))
              return
            end
          end
        end
        stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
        return
      end
      stop_run(g, format_no_route_note(opts, true), opts.keep_one_hp, ctx)
      return
    end
    run.target_tries = {}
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
    run.killed_uuids = {}
    if run.mode == "work" then
      local all_route_m = run.route
      local all_count = #all_route_m
      local ready = query_work_ready(g, world.id, all_route_m)
      local ready_route = planner.filter_work_route(all_route_m, ready)
      if #ready_route == 0 then
        run.boss_filler_active = false
        run.phase = "respawn_wait"
        run.work_refresh_next = elapsed + WORK_REFRESH_QUERY_GAP
        run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", all_count, WORK_REFRESH_QUERY_GAP)
        ctx.log(string.format("工作奇波刷新查询 · 地图=%d 当前无已刷新点位（0/%d），进入等待查询", world.id, all_count))
        return
      end
      local boss_only_filler = (active_daily.id == "") and route_has_non_boss(all_route_m) and (not route_has_non_boss(ready_route))
      run.boss_filler_active = boss_only_filler
      run.route = ready_route
      local pass_total = math.max(1, run.max_passes or 1)
      if boss_only_filler then
        ctx.log(string.format("工作奇波轮间插空 · 地图=%d 切图后仅首领刷新（%d/%d），先顺手抓捕（不计入轮数）",
          world.id, #ready_route, all_count))
      else
        ctx.log(string.format("工作奇波刷新查询 · 地图=%d 已刷新 %d/%d 个点位，开始第 %d/%d 轮",
          world.id, #ready_route, all_count, math.min(run.pass_done + 1, pass_total), pass_total))
      end
    end
    run.stop_idx = 1
    run.phase = "travel"
    if not run.boss_filler_active then
      begin_map_round(world.id, run.route)
    else
      run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #run.route)
    end
    return
  end

  -- 传送到下一个点位
  if run.phase == "travel" then
    -- 工作奇波：发起传送前实时复查目标站点全部 map_ids 的服务器状态，
    -- 仅当该站所有成员点位均明确返回 state==0（已在邻近站点顺手清空）时才跳过，避免白跑传送或漏掉同站其他未清点位。
    if run.mode == "work" then
      while run.route[run.stop_idx] do
        local cand = run.route[run.stop_idx]
        local mids = planner.node_map_ids(cand)
        if #mids == 0 then break end
        local id_strs = {}
        for i = 1, #mids do id_strs[i] = tostring(mids[i]) end
        local raw_st = call_bridge(g, string.format("work_live_points(%d,%q)", world.id, table.concat(id_strs, ",")))
        local state_map = {}
        if type(raw_st) == "string" then
          for id_s, st_s in raw_st:gmatch("(%d+):(%-?%d+)") do
            local id_n = tonumber(id_s)
            if id_n then state_map[id_n] = tonumber(st_s) end
          end
        end
        local all_zero = true
        for _, mid in ipairs(mids) do
          if state_map[mid] ~= 0 then
            all_zero = false
            break
          end
        end
        if all_zero then
          ctx.log(string.format("工作奇波 · 跳过已清空点位 站点=%d/%d %s（map_ids=%s，已在邻近站点顺手清理）",
            run.stop_idx, #run.route, cand.name or "", table.concat(id_strs, ",")))
          run.stop_idx = run.stop_idx + 1
        else
          break
        end
      end
    end
    local stop = run.route[run.stop_idx]
    if not stop then
      -- 轮间插空清首领结束：不计入正式轮数，也不重置野怪冷却基准；剩余等待足够时撤回安全传送点继续等下一波首领或正式开轮
      if run.boss_filler_active then
        run.boss_filler_active = false
        if run.mode == "work" then
          if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
            run.work_refresh_next = elapsed + 5.0
            return
          end
          if tp_since_cleanup > 0 then
            maybe_cleanup_assets(g, ctx, true)
          end
          local retreated = false
          if world.id > 0 then
            local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
            if rtr == "ok" then
              retreated = true
              tp_recover_until = elapsed + 35.0
              ctx.log(string.format("工作奇波轮间插空 · 地图=%d 本波首领已抓完，撤回安全传送点继续等待普通点位刷新（已完成 %d/%d 轮）",
                world.id, run.pass_done, math.max(1, run.max_passes or 1)))
            else
              ctx.log(string.format("工作奇波轮间插空 · 地图=%d 本波首领已抓完，继续等待普通点位刷新（已完成 %d/%d 轮）",
                world.id, run.pass_done, math.max(1, run.max_passes or 1)))
            end
          end
          run.phase = "respawn_wait"
          run.work_refresh_next = retreated and (elapsed + 5.0) or (elapsed + WORK_REFRESH_QUERY_GAP)
          run.note = "轮间首领已抓完 · 继续等待普通工作奇波刷新"
          return
        end
        run.filler_poll_at = elapsed + 5.0
        local wait_sec = opts.respawn_wait_sec or 0
        local remain = ((run.respawn_base or elapsed) + wait_sec) - elapsed
        local unlimited_pass = is_dex_only_tour(run.mode, opts)
        local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
        local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
        if remain >= 10 and world.id > 0 then
          local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
          if rtr == "ok" then
            tp_recover_until = elapsed + 35.0
            ctx.log(string.format("轮间清首领 · 本波首领已清理完毕，撤回安全传送点继续等待野怪刷新（剩 %s）", format_countdown(remain)))
          end
        end
        run.phase = "respawn_wait"
        if remain > 0 then
          run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", format_countdown(remain), pass_tag)
        end
        return
      end
      -- 工作奇波的一轮 = 清空一波已刷新点位（在下方按实时查询结果结算），这里不再按批次自动加轮数
      if run.mode ~= "work" then
        run.pass_done = run.pass_done + 1
      end
      -- 首领巡回模式（含 tour 模式仅勾珍稀首领/珍稀首领+幻兽）：支持「清完今日全部剩余次数为止」与按轮数+双图轮替
      if is_boss_clear_tour(run.mode, opts) then
        run.boss_clear_all = run.force_boss_clear or (opts.boss_clear_all ~= false)
        if not run.boss_clear_all and run.pass_done >= run.max_passes then
          stop_run(g, string.format("已完成 %d 轮首领巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
          return
        end
        -- 按轮数模式且开启双图轮替：每跑完当前地图一轮就切去另一张地图继续下一轮
        if not run.boss_clear_all and opts.dual_map and (world.id == 100 or world.id == 101) then
          local next_city = (world.id == 100) and 101 or 100
          if #planner.build_route(next_city, run.mode, 0, 0, 0, opts, "") > 0 then
            local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
            if tr == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = next_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = elapsed + 45.0
              run.wait_until = elapsed + 2.0
              run.boss_last_switch_at = elapsed
              run.note = string.format("已完成%s第 %d/%d 轮，正在切换至%s…",
                world_display_name(world.id), run.pass_done, run.max_passes, world_display_name(next_city))
              last_map_reload_at = elapsed
              tps_since_reload = 0
              tp_since_cleanup = 0
              vram_baseline_mb = 0
              vram_baseline_ready_at = elapsed + 12.0
              return
            end
          end
        end
        local live_boss = call_bridge(g, "boss_live_points()") or ""
        local summary = planner.boss_route_summary(world.id, opts, live_boss)
        run.boss_summary = summary
        local anchor = run.map_first_stop[world.id]
        local sx, sy, sz = world.x, world.y, world.z
        if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
        local new_route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss)
        if #new_route > 0 then
          ctx.log(string.format("首领巡回连刷 · 地图=%d 完成第 %d 轮，立即可刷=%d 本图余=%d只/%d次",
            world.id, run.pass_done, #new_route, summary.total_bosses_left, summary.total_remain))
          run.route = new_route
          run.target_tries = {}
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
          run.killed_uuids = {}
          run.stop_idx = 1
          begin_map_round(world.id, run.route)
          if maybe_start_vram_reload(g, ctx, opts, "travel", true) then
            return
          end
          if tp_since_cleanup > 0 then
            maybe_cleanup_assets(g, ctx, true)
          end
          return
        end
        if summary.cooling_count > 0 then
          -- 双图轮替开启时，若本图全在冷却且距上次切图 >= 45s，优先切另一张未清完的地图清活首领
          if opts.dual_map and (world.id == 100 or world.id == 101) then
            local next_city = (world.id == 100) and 101 or 100
            if not run.boss_worlds_done[next_city] and (elapsed - (run.boss_last_switch_at or 0)) >= 45.0
              and #planner.build_route(next_city, run.mode, 0, 0, 0, opts, "") > 0 then
              local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
              if tr == "ok" then
                run.phase = "map_wait"
                run.map_wait_target = next_city
                run.map_wait_arrived = 0
                run.map_wait_deadline = elapsed + 45.0
                run.wait_until = elapsed + 2.0
                run.boss_last_switch_at = elapsed
                run.note = string.format("%s首领进入刷新冷却，先切换至%s继续清次…",
                  world_display_name(world.id), world_display_name(next_city))
                last_map_reload_at = elapsed
                tps_since_reload = 0
                tp_since_cleanup = 0
                vram_baseline_mb = 0
                vram_baseline_ready_at = elapsed + 12.0
                return
              end
            end
          end
          local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
          if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
            run.boss_wait_target_t = elapsed + cd
            run.boss_wait_poll_at = elapsed + 5.0
            run.boss_wait_deadline = elapsed + math.max(95, cd + 40)
            return
          end
          if tp_since_cleanup > 0 then
            maybe_cleanup_assets(g, ctx, true)
          end
          if cd >= 10 and world.id > 0 then
            local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
            if rtr == "ok" then
              tp_recover_until = elapsed + 35.0
              ctx.log(string.format("首领巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
            end
          end
          run.phase = "respawn_wait"
          run.boss_wait_target_t = elapsed + cd
          run.boss_wait_poll_at = elapsed + 5.0
          run.boss_wait_deadline = elapsed + math.max(95, cd + 40)
          run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
            format_countdown(cd), summary.total_bosses_left, summary.total_remain)
          ctx.log(string.format("首领巡回等待刷新 · 地图=%d 冷却中=%d只 预计=%ds 本图余=%d只/%d次",
            world.id, summary.cooling_count, cd, summary.total_bosses_left, summary.total_remain))
          return
        end
        -- 本图目标首领今日 5/5 次数已全清
        run.boss_worlds_done[world.id] = true
        if opts.dual_map and (world.id == 100 or world.id == 101) then
          local next_city = (world.id == 100) and 101 or 100
          if not run.boss_worlds_done[next_city] then
            local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
            if tr == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = next_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = elapsed + 45.0
              run.wait_until = elapsed + 2.0
              run.boss_last_switch_at = elapsed
              run.note = string.format("%s目标首领次数已清完，正在切换至%s…",
                world_display_name(world.id), world_display_name(next_city))
              last_map_reload_at = elapsed
              tps_since_reload = 0
              tp_since_cleanup = 0
              vram_baseline_mb = 0
              vram_baseline_ready_at = elapsed + 12.0
              return
            end
          end
        end
        stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
        return
      end
      -- 纯补图鉴模式忽略最大轮数限制，自动双图循环直到双大世界全部 5/5 补满后自动停止
      local dex_only_next = is_dex_only_tour(run.mode, opts)
      if run.mode ~= "work" and not dex_only_next and run.pass_done >= run.max_passes then
        stop_run(g, string.format("已完成 %d 轮巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
        return
      end
      if run.mode == "work" then
        -- 工作奇波：一轮 = 清空当前已刷新点位的一波。抓完当前批次先查询是否还有已刷新点位：
        -- 有则继续同一轮（不增加轮数），全部清完才计一轮并检查轮数上限。
        opts.work_player_lv = world.player_lv or 0
        local anchor_w = run.map_first_stop[world.id]
        local wx, wy, wz = world.x, world.y, world.z
        if anchor_w then wx, wy, wz = anchor_w.x, anchor_w.y, anchor_w.z end
        local live_boss_w = call_bridge(g, "boss_live_points()") or ""
        local all_route_w = planner.build_route(world.id, "work", wx, wy, wz, opts, live_boss_w)
        local ready_w = query_work_ready(g, world.id, all_route_w)
        local ready_route_w = planner.filter_work_route(all_route_w, ready_w)
        local pass_total_w = math.max(1, run.max_passes or 1)
        -- 若全图包含普通工作奇波且此时仅剩 1 分钟 CD 的首领复活，普通点位已全部清完：直接记完本轮，
        -- 避免被反复刷新的首领卡在当前轮（后续若仍有剩余轮数，会在 respawn_wait 间隙插空抓首领且不计轮数）。
        local has_more_normal = (not route_has_non_boss(all_route_w)) or route_has_non_boss(ready_route_w)
        if #ready_route_w > 0 and has_more_normal then
          ctx.log(string.format("工作奇波刷新查询 · 地图=%d 仍有 %d/%d 个点位已刷新，继续第 %d/%d 轮",
            world.id, #ready_route_w, #all_route_w, math.min(run.pass_done + 1, pass_total_w), pass_total_w))
          run.route = ready_route_w
          run.target_tries = {}
          run.press_tries = {}
          run.press_zero_streak = {}
          run.press_started = {}
          run.press_last_hp = {}
          run.press_last_progress = {}
          run.killed_uuids = {}
          run.stop_idx = 1
          run.phase = "travel"
          run.note = ""
          begin_map_round(world.id, run.route)
          return
        end
        run.pass_done = run.pass_done + 1
        if run.pass_done >= pass_total_w then
          stop_run(g, string.format("已完成 %d 轮巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
          return
        end
      end
      local need_dex_next = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
      local dex_incomplete = need_dex_next and query_dex_incomplete(g) or ""
      local has_dex_data = false
      if need_dex_next then
        has_dex_data = planner.parse_dex_incomplete(dex_incomplete)
      end
      -- 双图轮替（新芽山谷 100 <-> 弗利斯城邦 101）：巡回星结 / 工作奇波按开关启用，纯补图鉴默认始终启用
      if (opts.dual_map or dex_only_next) and (run.mode == "tour" or run.mode == "work" or run.mode == "route" or run.mode == "dex") and (world.id == 100 or world.id == 101) then
        local next_city = (world.id == 100) and 101 or 100
        local next_opts = {}
        for key, value in pairs(opts) do next_opts[key] = value end
        next_opts.work_player_lv = world.player_lv or 0
        local next_route = planner.build_route(next_city, run.mode, world.x, world.y, world.z, next_opts, "", dex_incomplete)
        if #next_route > 0 then
          local res = call_bridge(g, string.format("transfer_map(%d)", next_city))
          if res == "ok" then
            run.phase = "map_wait"
            run.map_wait_target = next_city
            run.map_wait_arrived = 0
            run.map_wait_deadline = elapsed + 45.0
            run.wait_until = elapsed + 2.0
            run.note = string.format("正在切换大地图至%s…", world_display_name(next_city))
            last_map_reload_at = elapsed
            tps_since_reload = 0
            tp_since_cleanup = 0
            vram_baseline_mb = 0
            vram_baseline_ready_at = elapsed + 12.0
            return
          end
        else
          if not run.dual_skip_logged[next_city] then
            run.dual_skip_logged[next_city] = true
            ctx.log(string.format("双图轮替 · 跳过地图%d：没有符合当前筛选条件的点位（本次运行后续静默跳过）", next_city))
          end
        end
      end
      -- 补图鉴留守前先核实本图是否还有未满图鉴物种：全满则直接完成收工，不再白等 600 秒
      if run.mode == "dex" and has_dex_data then
        local remain_here = planner.build_route(world.id, "dex", world.x, world.y, world.z, opts, "", dex_incomplete)
        if #remain_here == 0 then
          stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
          return
        end
      end
      -- 工作奇波：不按时间倒计时，轮末先触发显存/资源清理并撤回安全传送点，再进入实时查询轮询等待点位刷新
      if run.mode == "work" then
        if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
          run.work_refresh_next = elapsed + 5.0
          return
        end
        if tp_since_cleanup > 0 then
          maybe_cleanup_assets(g, ctx, true)
        end
        local retreated = false
        if world.id > 0 then
          local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
          if rtr == "ok" then
            retreated = true
            tp_recover_until = elapsed + 35.0
            ctx.log(string.format("巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
          end
        end
        run.phase = "respawn_wait"
        run.work_refresh_next = retreated and (elapsed + 5.0) or (elapsed + WORK_REFRESH_QUERY_GAP)
        run.note = "等待工作奇波刷新 · 查询全图点位…"
        ctx.log(string.format("巡回等待刷新 · 地图=%d 第 %d 轮已完成（抓%d），改为查询全图工作点位实时刷新状态",
          world.id, run.pass_done, run.caught))
        return
      end
      -- 本图留守准备下一轮：按本轮第 1 站开刷时间补足刷新冷却，并在安全边界检查是否需要跨图清显存
      local wait_sec = opts.respawn_wait_sec or 0
      local prev_start = run.map_round_started[world.id]
      if prev_start and wait_sec > 0 and (prev_start + wait_sec) > elapsed then
        local remain = (prev_start + wait_sec) - elapsed
        local unlimited_pass = (run.mode == "dex")
        local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
        local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
        run.respawn_base = prev_start
        if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
          return
        end
        if tp_since_cleanup > 0 then
          maybe_cleanup_assets(g, ctx, true)
        end
        if remain >= 10 and world.id > 0 then
          local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
          if rtr == "ok" then
            tp_recover_until = elapsed + 35.0
            ctx.log(string.format("巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
          end
        end
        run.phase = "respawn_wait"
        run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", format_countdown(remain), pass_tag)
        ctx.log(string.format("巡回等待刷新 · 地图=%d 第 %d 轮已耗时=%.0fs 需等待=%s 准备%s",
          world.id, run.pass_done, elapsed - prev_start, format_countdown(remain), pass_tag))
        return
      end
      local live_boss = call_bridge(g, "boss_live_points()") or ""
      opts.work_player_lv = world.player_lv or 0
      local anchor = run.map_first_stop[world.id]
      local sx, sy, sz = world.x, world.y, world.z
      if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
      run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
      if #run.route == 0 then
        if run.mode == "dex" and has_dex_data then
          stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
        else
          stop_run(g, format_no_route_note(opts, false), opts.keep_one_hp, ctx)
        end
        return
      end
      run.target_tries = {}
      run.press_tries = {}
      run.press_zero_streak = {}
      run.press_started = {}
      run.press_last_hp = {}
      run.press_last_progress = {}
      run.killed_uuids = {}
      run.stop_idx = 1
      begin_map_round(world.id, run.route)
      if maybe_start_vram_reload(g, ctx, opts, "travel", true) then
        return
      end
      if tp_since_cleanup > 0 then
        maybe_cleanup_assets(g, ctx, true)
      end
      return
    end
    if maybe_start_vram_reload(g, ctx, opts, "travel", false) then
      return
    end
    if tp_since_cleanup >= CLEANUP_EVERY_TPS then
      maybe_cleanup_assets(g, ctx, false)
    end
    ctx.log(string.format("巡回传送诊断 · 开始 模式=%s 地图=%d 站点=%d/%d %s 起点=(%.2f,%.2f,%.2f) 目标=(%.2f,%.2f,%.2f)",
      run.mode, world.id, run.stop_idx, #run.route, stop.name or "", world.x, world.y, world.z, stop.x, stop.y, stop.z))
    tp_trace = nil
    local res = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,8.0)", stop.x, stop.y, stop.z))
    if res ~= "ok" then
      ctx.log("巡回传送诊断 · 启动失败 " .. tostring(res))
      run.stop_idx = run.stop_idx + 1
      run.note = "跳过无法到达的点位"
      return
    end
    tp_trace = { world = world.id, x = stop.x, y = stop.y, z = stop.z }
    run.tp_holding = true
    run.phase = "landing"
    local stop_label = stop.name or ""
    if stop.boss_remain ~= nil and stop.boss_max ~= nil and stop.boss_max > 0 then
      stop_label = string.format("%s（今日剩 %d/%d）", stop_label, stop.boss_remain, stop.boss_max)
    end
    run.note = string.format("等待地形加载: %s", stop_label)
    return
  end

  -- 等待原生传送到位（由 on_tick 每帧驱动 tp_tick）
  if run.phase == "revive_return" then
    if not run.tp_holding then
      run.phase = "work"
      run.wait_until = elapsed + 0.5
      run.note = "已返回阵亡前位置，继续附近星结"
    end
    return
  end

  if run.phase == "landing" then
    if not run.tp_holding then
      run.phase = "settle"
      run.wait_until = elapsed + opts.settle_sec
    end
    return
  end

  -- 等待超距目标短距拉近到位
  if run.phase == "approach" then
    if not run.tp_holding then
      run.approach_target_uuid = nil
      run.phase = "work"
      run.wait_until = elapsed + 0.35
    end
    return
  end

  -- 落地等待实体加载（若仍处于 loading 或 AOI 暂停，顺延等待，绝不在加载中耗尽落地时间）
  if run.phase == "settle" then
    if not scene_fully_settled() then
      run.wait_until = elapsed + opts.settle_sec
      return
    end
    if elapsed < run.wait_until then return end
    run.phase = "work"
    run.stop_until = elapsed + opts.stay_sec
    run.stop_hard_until = elapsed + math.max(opts.stay_sec * 4.0, 45.0)
    run.stop_throws = 0
    run.stop_cleared_next_check = 0
    run.stop_all_map_ids_zero = false
    run.empty_confirm_since = 0
    run.empty_confirm_scans = 0
    run.uncatchable_wait = {}
    run.approach_tries = {}
    run.approach_target_uuid = nil
    return
  end

  local function extend_stop_window(extra_sec)
    if run.mode == "nearby" or run.once_mode then return end
    local want = elapsed + (extra_sec or 3.0)
    if run.stop_hard_until > 0 and want > run.stop_hard_until then
      want = run.stop_hard_until
    end
    if want > run.stop_until then
      run.stop_until = want
    end
  end

  -- 等待当前星结事务结果
  if run.phase == "catch_wait" then
    local poll = call_bridge(g, "catch_poll()")
    if type(poll) ~= "string" then return end
    local st, _, err = poll:match("^([^|]*)|([^|]*)|(.*)$")
    if st == "running" then return end
    local cur_t = run.current_target
    if st == "ok" then
      run.caught = run.caught + 1
      run.note = "星结成功: " .. (cur_t and cur_t.name or "")
      if cur_t and cur_t.uuid then
        run.uncatchable_wait[cur_t.uuid] = nil
      end
      if cur_t and planner.is_mythical_boss(cur_t.pet_id) then
        mark_mythical_spent_this_week(g, ctx, "本周已成功星结 " .. tostring(cur_t.name or ""))
      end
      extend_stop_window(3.0)
    elseif st == "miss" then
      run.missed = run.missed + 1
      run.note = "星结挣脱，准备重试"
      if cur_t and cur_t.uuid then
        local uw = run.uncatchable_wait[cur_t.uuid]
        if uw and uw.probed then
          uw.probe_accepted = true
        end
      end
      -- 挣脱后奇波会有短暂弹球动画/不可星结窗口，顺延停留避免半途飞走
      extend_stop_window(3.5)
    elseif st == "fail" then
      run.missed = run.missed + 1
      run.note = "星结异常: " .. tostring(err)
      local err_s = tostring(err or "")
      local uw = cur_t and cur_t.uuid and run.uncatchable_wait[cur_t.uuid] or nil
      if cur_t and cur_t.uuid and (
        (uw and uw.probed) or
        err_s:find("^catch_err_") or
        err_s:find("^card_err_")
      ) then
        local max_t = planner.effective_max_tries(cur_t, opts)
        run.target_tries[cur_t.uuid] = max_t
        if err_s == "catch_err_15145" and planner.is_mythical_boss(cur_t.pet_id) then
          mark_mythical_spent_this_week(g, ctx, "服务器返回15145(本周无余次)")
          extend_stop_window(8.0)
          ctx.log(string.format("幻域兽次数用尽 · 目标=%s 实体=%d 转为原地直接击杀",
            tostring(cur_t.name or ""), tonumber(cur_t.eid) or 0))
        end
        pcall(call_bridge, g, "dismiss_popups(true)")
        ctx.log(string.format("星结跳过 · 服务器拒绝 目标=%s 实体=%d 原因=%s",
          tostring(cur_t.name or ""), tonumber(cur_t.eid) or 0, err_s))
      else
        extend_stop_window(2.5)
      end
    end
    run.current_target = nil
    if run.once_mode then
      stop_run(g, run.note, opts.keep_one_hp, ctx)
      return
    end
    run.phase = "work"
    run.wait_until = elapsed + (st == "ok" and 0.15 or 0.45)
    return
  end

  -- work 阶段：扫描并挑一个目标执行星结或击杀
  if run.phase == "work" then
    -- 严格保护：仍在 loading / AOI 暂停 / 传送态时绝不空扫、绝不扣停留时间、绝不提前离站
    if not scene_fully_settled() then
      run.empty_confirm_since = 0
      run.empty_confirm_scans = 0
      if run.mode ~= "nearby" and not run.once_mode then
        extend_stop_window(math.max(opts.settle_sec, 2.5))
      end
      return
    end
    if elapsed < run.wait_until then return end
    refresh_scan(g, ctx)
    -- 若扫描结果已确认客户端本周无幻域兽次数，立即写入本周持久化标记（周一 04:00 重置）
    for _, m in ipairs(last_monsters) do
      if m.is_boss and planner.is_mythical_boss(m.pet_id)
        and (m.mythical_catch_avail == false or m.catch_reject == 6) then
        mark_mythical_spent_this_week(g, ctx, "客户端确认本周无余次")
        break
      end
    end
    opts.work_player_lv = world.player_lv or 0
    opts.mythical_exhausted = is_mythical_spent_this_week(g)
    local keywords = (run.mode == "boss") and planner.boss_keywords(opts) or planner.parse_keywords(opts.keywords)
    local work_set = nil
    if run.mode == "work" then
      local cur_th = planner.resolve_work_thresholds(
        opts.work_jobs or opts.work_job, world.player_lv or 0,
        opts.work_score_mode, opts.work_job_scores, opts.work_min_score)
      work_set = planner.work_pet_set(opts.work_jobs or opts.work_job, world.player_lv, cur_th)
    end
    local decide_opts = opts
    if run.once_unfiltered then
      decide_opts = {}
      for k, v in pairs(opts) do decide_opts[k] = v end
      decide_opts.once_unfiltered = true
    end

    -- 附近星结模式：定期清理已离开视野的旧 UUID，并允许达重试上限的目标在冷却后恢复重试
    if run.mode == "nearby" and not run.once_mode then
      local alive_uuids = {}
      for _, m in ipairs(last_monsters) do
        if m.uuid and m.uuid ~= "" then alive_uuids[m.uuid] = true end
      end
      for u in pairs(run.target_tries) do
        if not alive_uuids[u] then
          run.target_tries[u] = nil
          run.press_tries[u] = nil
          run.press_zero_streak[u] = nil
          run.press_started[u] = nil
          run.press_last_hp[u] = nil
          run.press_last_progress[u] = nil
          run.uncatchable_wait[u] = nil
          run.approach_tries[u] = nil
          run.target_cooldown_until[u] = nil
        elseif run.target_cooldown_until[u] and elapsed >= run.target_cooldown_until[u] then
          run.target_tries[u] = nil
          run.press_tries[u] = nil
          run.press_zero_streak[u] = nil
          run.press_started[u] = nil
          run.press_last_hp[u] = nil
          run.press_last_progress[u] = nil
          run.uncatchable_wait[u] = nil
          run.approach_tries[u] = nil
          run.target_cooldown_until[u] = nil
        end
      end
    end

    local function uncatchable_wait_sec_for(m)
      if m then
        local hp = tonumber(m.hp) or 0
        local mhp = tonumber(m.max_hp) or 0
        if hp <= 5 or (mhp > 0 and (hp / mhp) <= 0.12) then
          return UNCATCHABLE_LOW_HP_WAIT_SEC
        end
      end
      return UNCATCHABLE_WAIT_SEC
    end

    local function target_weaken_goal(m)
      if m.hostile == false or m.max_hp <= 0 then return false, 0 end
      local ratio = m.hp / m.max_hp
      -- 官方客户端明确报 4（HpAbove）或配表存在明确捕捉血线 catch_ratio 时，无论首领还是普通奇波都先压到血线以下
      if m.catch_reject == 4 then
        local goal = (m.catch_ratio and m.catch_ratio > 0) and math.max(0.05, m.catch_ratio - 0.04) or 0.15
        return true, goal
      end
      if (not m.is_boss) and m.catch_ratio and m.catch_ratio > 0 and ratio > math.max(0.05, m.catch_ratio - 0.02) then
        return true, math.max(0.05, m.catch_ratio - 0.04)
      end
      -- 世界首领普遍带有 catchHp 捕捉血线门槛（15%~30%），待抓首领强制安全锁 1 血并压到捕捉线以下
      if m.is_boss then
        local goal = (m.catch_ratio and m.catch_ratio > 0) and math.max(0.05, m.catch_ratio - 0.04) or 0.15
        if (m.catch_ratio and m.catch_ratio > 0 and ratio > math.max(0.05, m.catch_ratio - 0.02))
          or ((not m.catchable) and ratio > 0.15)
          or (opts.press_hp and ratio > 0.15) then
          return true, goal
        end
        return false, 0
      end
      -- 普通奇波压血策略：普通色非稀有怪「首投免压血直投、挣脱再压至 ≤5%」，
      -- 让高捕率怪（水岩灵/落星猫等）1 球秒抓零进战，低捕率怪（蓝角刺等）挣脱后直接压到底拉满捕获率；
      -- 异色/闪光/星彩/稀有怪仍保持首投前压血稳抓。
      if opts.press_hp then
        local tries = run.target_tries[m.uuid] or 0
        local is_high_val = (tonumber(m.special) or 0) > 0 or m.rare
        if (tries >= 1 or is_high_val) and ratio > 0.08 then
          return true, 0.05
        end
      end
      return false, 0
    end

    local pick_ready, pick_far_ready, pick_pending, pick_kill = nil, nil, nil, nil
    local nearby_alive = 0
    local inspect_range = math.max(opts.range or 45, 55)
    for _, m in ipairs(last_monsters) do
      if (m.dist or 9999) <= inspect_range then
        nearby_alive = nearby_alive + 1
      end
      local act = planner.decide_action(m, run.mode, decide_opts, work_set, keywords)
      if act == "catch" then
        local tries = run.target_tries[m.uuid] or 0
        local max_t = planner.effective_max_tries(m, opts)
        if tries < max_t then
          local ptries = run.press_tries[m.uuid] or 0
          local max_press = m.is_boss and 120 or 10
          local want_weaken = target_weaken_goal(m)
          local need_weaken = want_weaken and ptries < max_press
          local uw = run.uncatchable_wait[m.uuid]
          local ready_now = (not opts.require_catchable) or m.catchable or need_weaken or (uw and (elapsed - uw.since) >= uncatchable_wait_sec_for(m))
          local in_approach_range = (m.dist or 9999) <= CATCH_APPROACH_DIST
          if ready_now and in_approach_range then
            if not pick_ready then pick_ready = m end
          elseif ready_now then
            if not pick_far_ready then pick_far_ready = m end
          else
            if not pick_pending then pick_pending = m end
          end
        elseif run.mode == "nearby" and not run.once_mode and not run.target_cooldown_until[m.uuid] then
          run.target_cooldown_until[m.uuid] = elapsed + NEARBY_RETRY_COOLDOWN
        end
      elseif act == "kill" and not run.killed_uuids[m.uuid] then
        if not pick_kill then pick_kill = m end
      end
    end
    local pick_catch = pick_ready or pick_far_ready or pick_pending
    if pick_catch or pick_kill then
      run.empty_confirm_since = 0
      run.empty_confirm_scans = 0
    end

    if pick_catch then
      local max_target_tries = planner.effective_max_tries(pick_catch, opts)
      local pick_opts = opts
      if opts.mode ~= run.mode then
        pick_opts = {}
        for k, v in pairs(opts) do pick_opts[k] = v end
        pick_opts.mode = run.mode
      end
      local ball = planner.pick_ball(pick_catch, world.cards, world.cur_ball, pick_opts)
      if ball <= 0 then
        if opts.auto_craft then
          local normal_order = planner.effective_card_order(opts.normal_card_priority, opts.normal_ball, false)
          local craft_id = normal_order[1] or 0
          if craft_id > 0 then
            call_bridge(g, string.format("craft_card(%d,%d)", craft_id, opts.craft_target))
          end
        end
        stop_run(g, "背包无可用星结卡，已停止", opts.keep_one_hp, ctx)
        return
      end
      -- 超距目标先拉近再压血/投卡，彻底杜绝 >32m 协议直投触发服务器 21607「星结异常」
      local dist_now = tonumber(pick_catch.dist) or 0
      if dist_now > CATCH_APPROACH_DIST then
        local auuid = pick_catch.uuid
        local atries = run.approach_tries[auuid] or 0
        if run.mode ~= "nearby" and atries < CATCH_APPROACH_MAX_TRIES then
          local dx = (world.x or pick_catch.x) - pick_catch.x
          local dz = (world.z or pick_catch.z) - pick_catch.z
          local hd = math.sqrt(dx * dx + dz * dz)
          local ax, ay, az = pick_catch.x, pick_catch.y, pick_catch.z
          if hd > 6.5 then
            local k = 6.0 / hd
            ax = pick_catch.x + dx * k
            az = pick_catch.z + dz * k
          end
          run.approach_tries[auuid] = atries + 1
          local ares = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,6.0)", ax, ay, az))
          if ares == "ok" then
            tp_trace = { world = world.id, x = ax, y = ay, z = az }
            run.tp_holding = true
            run.phase = "approach"
            run.approach_target_uuid = auuid
            run.uncatchable_wait[auuid] = nil
            if run.stop_hard_until > 0 and (elapsed + 8.0) > run.stop_hard_until then
              run.stop_hard_until = elapsed + 8.0
            end
            extend_stop_window(8.0)
            run.note = string.format("靠近目标: %s (%.1fm)", pick_catch.name, dist_now)
            ctx.log(string.format("星结靠近 · 目标超距先拉近 目标=%s 实体=%d 距=%.1fm 第%d/%d次 落点=(%.2f,%.2f,%.2f)",
              tostring(pick_catch.name or ""), pick_catch.eid, dist_now, atries + 1, CATCH_APPROACH_MAX_TRIES, ax, ay, az))
            return
          else
            ctx.log(string.format("星结靠近 · 启动失败 目标=%s 实体=%d 距=%.1fm 原因=%s",
              tostring(pick_catch.name or ""), pick_catch.eid, dist_now, tostring(ares)))
          end
        end
        if dist_now > CATCH_DIRECT_THROW_MAX_DIST then
          run.note = string.format("%s 距离过远，跳过", pick_catch.name)
          ctx.log(string.format("星结跳过 · 超出安全星结距离，放弃强投 目标=%s 实体=%d 距=%.1fm",
            tostring(pick_catch.name or ""), pick_catch.eid, dist_now))
          run.target_tries[auuid] = max_target_tries
          run.wait_until = elapsed + 0.35
          return
        end
      end
      -- 首领自动安全压血至 catchHp 以下 / 普通奇波按 press_hp 压血（锁 1 血兜底绝不打死）
      local ptries = run.press_tries[pick_catch.uuid] or 0
      local max_press = pick_catch.is_boss and 120 or 10
      local want_weaken, stop_ratio = target_weaken_goal(pick_catch)
      if want_weaken and ptries < max_press then
        local puuid = pick_catch.uuid
        run.press_started[puuid] = run.press_started[puuid] or elapsed
        local prev_php = run.press_last_hp[puuid]
        local burst = pick_catch.is_boss and 16 or 8
        local raw_hit = call_bridge(g, string.format("hit_entity_ex(%d,%d,true,%.3f)", pick_catch.eid, burst, stop_ratio))
        local hits_s, _, hp_s, mhp_s = tostring(raw_hit or "0|0|0|1|1"):match("^(%d+)|(%d+)|([^|]+)|([^|]+)")
        local hits = tonumber(hits_s) or 0
        local hp_now = tonumber(hp_s) or pick_catch.hp
        local mhp_now = tonumber(mhp_s) or pick_catch.max_hp
        local pct = (mhp_now > 0) and ((hp_now / mhp_now) * 100) or 0
        if prev_php == nil or hp_now < prev_php - 0.5 then
          run.press_last_hp[puuid] = hp_now
          run.press_last_progress[puuid] = elapsed
        end
        run.press_tries[puuid] = ptries + 1
        run.note = string.format("安全压血中: %s (%.0f%%)", pick_catch.name, pct)
        if hits == 0 then
          local z = (run.press_zero_streak[puuid] or 0) + 1
          run.press_zero_streak[puuid] = z
          if z >= 6 then
            run.press_tries[puuid] = max_press
          end
        else
          run.press_zero_streak[puuid] = 0
        end
        local press_spent = elapsed - (run.press_started[puuid] or elapsed)
        local press_stall = elapsed - (run.press_last_progress[puuid] or run.press_started[puuid] or elapsed)
        if pick_catch.is_boss and (press_spent >= 45.0 or (press_stall >= 12.0 and run.press_tries[puuid] >= 6)) then
          run.press_tries[puuid] = max_press
        end
        if run.stop_hard_until > 0 and (elapsed + 6.0) > run.stop_hard_until then
          run.stop_hard_until = elapsed + 6.0
        end
        extend_stop_window(4.5)
        run.wait_until = elapsed + 0.16
        return
      end
      -- 官方客户端明确返回非血量拒绝码（如 6=周限幻域兽次数用尽 / 不可星结状态），严禁强投触发游戏弹窗
      if pick_catch.catch_reject and pick_catch.catch_reject > 0 and pick_catch.catch_reject ~= 4 then
        if pick_catch.catch_reject == 6 and planner.is_mythical_boss(pick_catch.pet_id) then
          mark_mythical_spent_this_week(g, ctx, "客户端拒绝码6(本周无余次)")
          run.note = string.format("%s 本周已无星结次数，直接击杀", pick_catch.name)
          ctx.log(string.format("幻域兽无余次 · 转直接击杀 目标=%s 实体=%d 拒绝码=%d",
            tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.catch_reject))
          extend_stop_window(8.0)
          run.wait_until = elapsed + 0.15
          return
        end
        run.note = string.format("%s 当前不可星结，跳过", pick_catch.name)
        ctx.log(string.format("星结跳过 · 客户端明确不可星结 目标=%s 实体=%d 拒绝码=%d 血=%.0f/%.0f",
          tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.catch_reject, pick_catch.hp or 0, pick_catch.max_hp or 0))
        run.target_tries[pick_catch.uuid] = max_target_tries
        run.wait_until = elapsed + 0.35
        return
      end
      -- 世界首领血量仍未压到捕捉线以下（如出生无敌/免疫导致压血失败）时，严禁满血强投触发 21607 报错
      if pick_catch.is_boss and (want_weaken or pick_catch.catch_reject == 4) then
        run.note = string.format("%s 血量未压至捕捉线，跳过", pick_catch.name)
        ctx.log(string.format("星结跳过 · 首领血量未达捕捉线，放弃直投 目标=%s 实体=%d 血=%.0f/%.0f 拒绝码=%d",
          tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.hp or 0, pick_catch.max_hp or 0, pick_catch.catch_reject or -1))
        run.target_tries[pick_catch.uuid] = max_target_tries
        run.wait_until = elapsed + 0.35
        return
      end
      if opts.require_catchable and not pick_catch.catchable then
        if pick_catch.table_catchable == false then
          run.note = string.format("%s 不可星结，跳过", pick_catch.name)
          ctx.log(string.format("星结跳过 · 物种不可星结 目标=%s 实体=%d 距=%.1fm",
            tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0))
          run.target_tries[pick_catch.uuid] = max_target_tries
          run.wait_until = elapsed + 0.35
          return
        end
        local uw = run.uncatchable_wait[pick_catch.uuid]
        local need_wait_sec = uncatchable_wait_sec_for(pick_catch)
        if not uw then
          run.uncatchable_wait[pick_catch.uuid] = { since = elapsed, probed = false, probe_accepted = false }
          run.note = string.format("等待可星结状态: %s", pick_catch.name)
          extend_stop_window(3.0)
          run.wait_until = elapsed + 0.25
          return
        end
        local waited = elapsed - uw.since
        if not uw.probe_accepted and waited < need_wait_sec then
          run.note = string.format("等待可星结状态: %s", pick_catch.name)
          extend_stop_window(2.5)
          run.wait_until = elapsed + 0.25
          return
        end
        if not uw.probed then
          uw.probed = true
          ctx.log(string.format("星结兜底 · 客户端暂判不可星结(已等%.1fs)，尝试协议直投 目标=%s 实体=%d 距=%.1fm 血=%.0f/%.0f",
            waited, tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0, pick_catch.hp or 0, pick_catch.max_hp or 0))
        elseif not uw.probe_accepted then
          run.note = string.format("%s 暂不可星结，跳过", pick_catch.name)
          ctx.log(string.format("星结跳过 · 客户端持续不可星结 目标=%s 实体=%d 距=%.1fm 血=%.0f/%.0f",
            tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0, pick_catch.hp or 0, pick_catch.max_hp or 0))
          run.target_tries[pick_catch.uuid] = max_target_tries
          run.wait_until = elapsed + 0.35
          return
        end
      elseif pick_catch.catchable then
        run.uncatchable_wait[pick_catch.uuid] = nil
      end
      run.target_tries[pick_catch.uuid] = (run.target_tries[pick_catch.uuid] or 0) + 1
      local name = tostring(pick_catch.name or ""):gsub("[%c]", " ")
      local res = call_bridge(g, string.format("catch_begin(%d,%d,%q)", pick_catch.eid, ball, name))
      if res == "ok" then
        run.stop_throws = run.stop_throws + 1
        extend_stop_window(3.5)
        local kind_tag = pick_catch.is_boss and "首领" or (pick_catch.special > 0 and planner.special_label(pick_catch.special) or "普通")
        ctx.log(string.format("星结卡 · 已提交 目标=%s(%s) 实体=%d 卡=%s(%d) 第%d/%d次",
          name, kind_tag, pick_catch.eid, card_names[ball] or "未知", ball, run.target_tries[pick_catch.uuid], max_target_tries))
        run.current_target = pick_catch
        local card_label = card_names[ball] and (card_names[ball] .. "卡") or ("卡" .. tostring(ball))
        run.note = string.format("星结提交中: %s（%s）", pick_catch.name, card_label)
        run.phase = "catch_wait"
        return
      else
        run.note = "提交星结失败: " .. tostring(res)
        ctx.log(string.format("星结卡 · 提交失败 目标=%s 实体=%d 选卡=%s(%d) 原因=%s",
          name, pick_catch.eid, card_names[ball] or "未知", ball, tostring(res)))
        if run.once_mode then stop_run(g, run.note, opts.keep_one_hp, ctx); return end
        extend_stop_window(2.5)
        run.wait_until = elapsed + 0.5
        return
      end
    end

    if pick_kill then
      local uuid = pick_kill.uuid
      run.kill_started[uuid] = run.kill_started[uuid] or elapsed
      run.kill_tries[uuid] = (run.kill_tries[uuid] or 0) + 1
      local prev_hp = run.kill_last_hp[uuid]
      local raw_hit = call_bridge(g, string.format("hit_entity_ex(%d,16,false,0)", pick_kill.eid))
      local hits_s, dead_s, hp_s, mhp_s = tostring(raw_hit or "0|0|0|1|1"):match("^(%d+)|(%d+)|([^|]+)|([^|]+)")
      local hits = tonumber(hits_s) or 0
      local dead = (tonumber(dead_s) or 0) == 1
      local hp_now = tonumber(hp_s) or pick_kill.hp
      local mhp_now = tonumber(mhp_s) or pick_kill.max_hp
      local pct = (mhp_now > 0) and ((hp_now / mhp_now) * 100) or 0
      if prev_hp == nil or hp_now < prev_hp - 0.5 then
        run.kill_last_hp[uuid] = hp_now
        run.kill_last_progress[uuid] = elapsed
      end
      local spent_sec = elapsed - (run.kill_started[uuid] or elapsed)
      local stall_sec = elapsed - (run.kill_last_progress[uuid] or run.kill_started[uuid] or elapsed)
      if hits == 0 then
        run.kill_zero_streak[uuid] = (run.kill_zero_streak[uuid] or 0) + 1
      else
        run.kill_zero_streak[uuid] = 0
      end
      if dead then
        run.killed_uuids[uuid] = true
        run.killed = run.killed + 1
        results.set_killed(run.killed)
        run.note = "已击杀普通首领: " .. pick_kill.name
        ctx.log(string.format("首领击杀 · 确认击杀 目标=%s 实体=%d 耗时=%.1fs 轮次=%d",
          tostring(pick_kill.name or ""), pick_kill.eid, spent_sec, run.kill_tries[uuid]))
        results.event(nil, "event", "", "", nil, nil, string.format("%s已击杀", tostring(pick_kill.name or "目标")))
        run.stop_throws = run.stop_throws + 1
        extend_stop_window(2.0)
        run.wait_until = elapsed + 0.40
      elseif spent_sec >= 45.0 or (stall_sec >= 12.0 and run.kill_tries[uuid] >= 6) or (run.kill_zero_streak[uuid] or 0) >= 6 then
        run.killed_uuids[uuid] = true
        run.note = string.format("击杀超时跳过: %s (剩%.0f%%)", pick_kill.name, pct)
        ctx.log(string.format("首领击杀 · 超时跳过 目标=%s 实体=%d 剩余血量=%.0f/%.0f(%.0f%%) 耗时=%.1fs 停滞=%.1fs 轮次=%d",
          tostring(pick_kill.name or ""), pick_kill.eid, hp_now, mhp_now, pct, spent_sec, stall_sec, run.kill_tries[uuid]))
        run.wait_until = elapsed + 0.5
      else
        -- 持续追伤直到真正死亡（兼容多管血条与转阶段无敌）
        run.note = string.format("击杀普通首领中: %s (%.0f%%)", pick_kill.name, pct)
        if run.stop_hard_until > 0 and (elapsed + 6.0) > run.stop_hard_until then
          run.stop_hard_until = elapsed + 6.0
        end
        extend_stop_window(4.5)
        run.wait_until = elapsed + 0.15
      end
      return
    end

    if run.once_mode then
      stop_run(g, "附近未找到符合条件的目标", opts.keep_one_hp, ctx)
      return
    end

    -- 巡回模式：确认已加载完毕且周边已刷出实体但无命中目标时，复核满 2 秒可安全提前跳下一站；
    -- 若处于 loading/AOI 暂停或周边尚无实体（可能仍在延迟流式加载），绝不提前离站，等待完整 stay_sec。
    if run.mode ~= "nearby" then
      -- 含首领的巡回中，若当前首领站刚落地已被出战奇波/外部伤害击杀（dead=1），补记击杀并立刻离站不再白等 10 秒
      local cur_stop_node = run.route[run.stop_idx]
      local stop_is_boss = (cur_stop_node == nil) or (cur_stop_node.kind == "b")
      if has_boss_in_run(run.mode, opts) and stop_is_boss and scene_fully_settled() and run.stop_throws == 0 then
        local ok_db, db_raw = pcall(call_bridge, g, "has_dead_boss_nearby(55)")
        if ok_db and type(db_raw) == "string" then
          local dead_eid_s, dead_name = db_raw:match("^1|(%d+)|(.*)$")
          local dead_eid = tonumber(dead_eid_s) or 0
          if dead_eid > 0 then
            local dkey = "dead_eid:" .. tostring(dead_eid)
            if not run.killed_uuids[dkey] then
              run.killed_uuids[dkey] = true
              run.killed = run.killed + 1
              results.set_killed(run.killed)
              local bname = (dead_name ~= "" and dead_name) or (cur_stop_node and cur_stop_node.name) or "首领"
              run.note = "已击杀首领: " .. bname
              ctx.log(string.format("首领击杀 · 确认击杀（队伍/外部伤害） 目标=%s 实体=%d", bname, dead_eid))
              results.event(nil, "event", "", "", nil, nil, string.format("%s已击杀", bname))
            end
            run.stop_throws = run.stop_throws + 1
            run.empty_confirm_since = 0
            run.empty_confirm_scans = 0
            run.stop_idx = run.stop_idx + 1
            run.phase = "travel"
            return
          end
        end
      end

      local can_early_leave = (run.mode == "dex")
        or (run.mode == "work")
        or (run.mode == "route" and (opts.rarity_filter ~= "all" or #keywords > 0))
        or (run.mode == "tour" and not is_boss_clear_tour(run.mode, opts) and (opts.rarity_filter ~= "all" or opts.tour_dex or opts.tour_species))
      -- 工作奇波站点扫空时，按当前 stop_throws 复核本站全部 map_ids 的服务器状态：
      -- 1) 有 map_ids 的站点（含多点质心合站）：必须服务器确认全部 map_ids == 0 才走 1.0s 极速离站，防止漏掉同站仍在流式加载的另一组；
      -- 2) 无 map_ids 的站点（如首领站）：本站已有交互（stop_throws > 0）后扫空即可 1.0s 快速离站。
      local cur_mids = (run.mode == "work") and planner.node_map_ids(cur_stop_node) or {}
      if run.mode == "work" and scene_fully_settled() and #cur_mids > 0
        and (not run.stop_all_map_ids_zero) and elapsed >= (run.stop_cleared_next_check or 0) then
        run.stop_cleared_next_check = elapsed + 0.6
        local id_strs = {}
        for i = 1, #cur_mids do id_strs[i] = tostring(cur_mids[i]) end
        local raw_st = call_bridge(g, string.format("work_live_points(%d,%q)", world.id, table.concat(id_strs, ",")))
        local state_map = {}
        if type(raw_st) == "string" then
          for id_s, st_s in raw_st:gmatch("(%d+):(%-?%d+)") do
            local id_n = tonumber(id_s)
            if id_n then state_map[id_n] = tonumber(st_s) end
          end
        end
        local all_zero = true
        for _, mid in ipairs(cur_mids) do
          if state_map[mid] ~= 0 then all_zero = false; break end
        end
        run.stop_all_map_ids_zero = all_zero
      end
      local stop_cleared
      if run.mode == "work" and #cur_mids > 0 then
        stop_cleared = run.stop_all_map_ids_zero
      else
        stop_cleared = (run.stop_throws or 0) > 0
      end
      local early_ready = false
      if can_early_leave and scene_fully_settled() and (nearby_alive > 0 or stop_cleared) then
        if run.empty_confirm_since <= 0 then
          run.empty_confirm_since = elapsed
          run.empty_confirm_scans = 1
        else
          run.empty_confirm_scans = run.empty_confirm_scans + 1
        end
        local need_confirm = stop_cleared and WORK_CLEARED_LEAVE_SEC or EARLY_LEAVE_CONFIRM_SEC
        if run.empty_confirm_scans >= EARLY_LEAVE_MIN_SCANS
          and (elapsed - run.empty_confirm_since) >= need_confirm then
          early_ready = true
        end
      else
        run.empty_confirm_since = 0
        run.empty_confirm_scans = 0
      end

      if early_ready or elapsed >= run.stop_until then
        if run.stop_throws == 0 and #last_monsters > 0 and not early_ready then
          local samples = {}
          for i = 1, math.min(4, #last_monsters) do
            local m = last_monsters[i]
            samples[#samples + 1] = string.format("%s(pet=%d,d=%.1fm,c=%d,tc=%d,hp=%.0f/%.0f,try=%d)",
              tostring(m.name or ""), m.pet_id or 0, m.dist or 0,
              m.catchable and 1 or 0, m.table_catchable ~= false and 1 or 0,
              m.hp or 0, m.max_hp or 0, run.target_tries[m.uuid] or 0)
          end
          local cur_s = run.route[run.stop_idx]
          ctx.log(string.format("巡回诊断 · 本站未投卡离站 站点=%d/%d %s 周边活怪=%d [%s]",
            run.stop_idx, #run.route, cur_s and cur_s.name or "", #last_monsters, table.concat(samples, "; ")))
        end
        run.empty_confirm_since = 0
        run.empty_confirm_scans = 0
        run.stop_idx = run.stop_idx + 1
        run.phase = "travel"
      else
        run.wait_until = elapsed + 0.5
      end
    else
      run.note = "附近扫描中 · 暂无符合条件目标"
      run.wait_until = elapsed + 0.8
    end
  end
end

local ok_bm, build_meta = pcall(require, "build_meta")
local BUILD_VERSION = (ok_bm and type(build_meta) == "table" and type(build_meta.full) == "string" and build_meta.full ~= "")
  and build_meta.full or "0.2.20+dev"

-- ---- 生命周期 ----
function mod.on_start(ctx)
  lua_mgr = nil
  helper_ready = false
  elapsed = 0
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
  last_action_seq = cfg_str(ctx, "revision", "") .. ":" .. cfg_str(ctx, "action", "")
  last_report = ""
  last_scan_json = ""
  last_score_recommendation = ""
  last_work_protect_snapshot = ""
  next_protect_snapshot = 0
  last_world = 0
  tp_since_cleanup = 0
  tps_since_reload = 0
  next_vram_check = 0
  last_map_reload_at = -9999
  vram_baseline_mb = 0
  vram_baseline_ready_at = 0
  logged_empty_scan = false
  world.player_lv = 0
  world.aoi_paused = false
  unready_since = 0
  tp_recover_until = 0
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
  tp_trace = nil
  grind_scene = nil
  grind_frame = { g = ctx and ctx.game, expired = grind_frame_expired }
  grind_state = { running = false }
  kibo_hk = nil
  last_grind_craft_at = -999
  grind_lock_check_at = 0
  if ensure_grind_modules(ctx) and grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.recover, grind_state, cfg_str(ctx, "action", ""))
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
  elapsed = elapsed + frame_dt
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
  if helper_ready and elapsed >= next_audit then
    next_audit = elapsed + (run.active and 0.5 or 2.0)
    flush_audit(g, ctx)
    results.flush(ctx)
  end

  -- 动作指令按 0.25s 检查；其余几十项配置按 1.0s 缓存读取，避免每帧(60FPS)执行上千次 INI 磁盘读取。
  local pending_action = ""
  -- 轮询一键每日 RunOnce Job 协议（daily_job.ini），仅在内存中临时覆盖配置，绝不修改 options.ini
  if elapsed >= active_daily.next_poll_at then
    active_daily.next_poll_at = elapsed + DAILY_POLL_GAP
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
          cached_opts = read_opts(ectx)
          next_opts = elapsed + OPTS_GAP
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

  if pending_action == "" and elapsed >= next_action_check then
    next_action_check = elapsed + ACTION_CHECK_GAP
    local rev = cfg_str(ctx, "revision", "")
    if rev ~= "" then
      local act = cfg_str(ctx, "action", "")
      local act_seq = rev .. ":" .. act
      if act ~= "" and act_seq ~= last_action_seq then
        last_action_seq = act_seq
        pending_action = act
        cached_opts = read_opts(effective_ctx(ctx))
        next_opts = elapsed + OPTS_GAP
        next_protect_snapshot = 0
      end
    end
  end
  if cached_opts == nil or elapsed >= next_opts then
    cached_opts = read_opts(effective_ctx(ctx))
    next_opts = elapsed + OPTS_GAP
  end
  local opts = cached_opts

  if pending_action == "" and deferred_action ~= "" then
    pending_action = deferred_action
  end
  if pending_action == "stop" then
    deferred_action = ""
    global_reconnect_wait.active = false
    if tp_trace then ctx.log("巡回传送诊断 · 已手动停止 阶段=" .. run.phase) end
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
    if helper_ready then flush_audit(g, ctx) end
    results.flush(ctx)
    report(ctx, "idle", status_summary())
    return
  end
  -- 非停止动作在真正进入执行分支前暂存为 deferred_action，防止读图/桥接未就绪/重连等待提前 return 导致丢单。
  if pending_action ~= "" and pending_action ~= "stop" then
    deferred_action = pending_action
  end

  -- 传送确认不受 world_ready 瞬时波动或节流限制。
  if run.tp_holding and helper_ready then
    local tstate = call_bridge(g, "tp_tick()")
    if tstate ~= "holding" then
      run.tp_holding = false
      if tstate == "done" then
        tp_since_cleanup = tp_since_cleanup + 1
        tps_since_reload = tps_since_reload + 1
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
      if tp_trace then
        local diag = call_bridge(g, "tp_diagnostics()")
        ctx.log("巡回传送诊断 · 结束 结果=" .. tostring(tstate) .. " " .. tostring(diag))
        tp_trace.observe_until = elapsed + 12.0
      end
      if tstate == "done" and not run.active then
        run.note = "已安全着陆"
      elseif tstate ~= "done" then
        run.note = "传送中断: " .. tostring(tstate)
        -- 远距离读图可能刚超过传送超时阈值但仍在加载尾部，保留缓冲并重置读图计时防止下一帧误判离开大世界。
        tp_recover_until = elapsed + 20.0
        if unready_since > 0 then unready_since = elapsed end
        if run.active and run.phase == "landing" then
          run.stop_idx = run.stop_idx + 1
          run.phase = "travel"
        elseif run.active and run.phase == "approach" then
          if run.approach_target_uuid then
            run.approach_tries[run.approach_target_uuid] = CATCH_APPROACH_MAX_TRIES
          end
          run.approach_target_uuid = nil
          run.phase = "work"
          run.wait_until = elapsed + 0.35
        elseif run.active and run.phase == "revive_return" then
          run.phase = "work"
          run.wait_until = elapsed + 0.5
        end
      else
        tp_recover_until = elapsed + 10.0
      end
    end
  end

  -- 远距离传送/区块流式加载瞬间 world_ready 可能短暂返回 false，给予宽限期避免刚传过去就被误停
  local function handle_world_unready()
    if run.active then
      local loading_phase = run.mode == "grind" or run.phase == "map_wait" or run.phase == "reload_out" or run.phase == "reload_back" or run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return" or run.phase == "landing" or run.phase == "approach" or run.phase == "settle" or run.tp_holding or elapsed < tp_recover_until
      local grace = loading_phase and 35.0 or 10.0
      if unready_since == 0 then unready_since = elapsed end
      if tp_trace and not tp_trace.unready_logged then
        tp_trace.unready_logged = true
        ctx.log("巡回传送诊断 · 场景暂不可用 阶段=" .. run.phase)
      end
      if (elapsed - unready_since) < grace then
        if helper_ready and (elapsed - unready_since) >= 3.0 and (elapsed - last_unready_ui_log) >= 15.0 then
          last_unready_ui_log = elapsed
          local ok_ui, blocking = pcall(call_bridge, g, "top_blocking_ui()")
          if ok_ui and type(blocking) == "string" and blocking ~= "" and blocking ~= RELOAD_SENTINEL then
            ctx.log("巡回传送诊断 · 顶层界面遮挡=" .. blocking)
          end
        end
        report(ctx, "running", status_summary("等待场景加载…"))
        return
      end
      if helper_ready then pcall(call_bridge, g, "clear_hp_locks()") end
      stop_run(g, "离开大世界，已自动停止", false, ctx)
      last_world = 0
      logged_empty_scan = false
      unready_since = 0
      report(ctx, "waiting_world", "离开大世界，已停止巡回")
      return
    end
    if last_world ~= 0 then
      if helper_ready then pcall(call_bridge, g, "clear_hp_locks()") end
      if kibo_hk and grind_mods.kibo_hotkey then pcall(grind_mods.kibo_hotkey.reset, kibo_hk, grind_scene) end
      last_world = 0
      logged_empty_scan = false
    end
    report(ctx, "waiting_world", "等待进入大世界…")
  end

  -- 落地/读图尾段（world_ready 尚未回正前的极短窗口）如果开启了常驻锁 1 血，也持续抢先给刚流式加载出的首领上锁
  if run.active and opts.keep_one_hp and helper_ready and (run.phase == "landing" or run.phase == "settle") and elapsed >= next_keep_hp then
    next_keep_hp = elapsed + KEEP_HP_GAP_ACTIVE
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
    if not helper_ready then return nil end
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
    tp_recover_until = elapsed + 8.0
    next_ready_check = 0
    pcall(refresh_world, g)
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
        run.wait_until = elapsed + 0.5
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
    elseif (elapsed - global_reconnect_wait.started_at) >= GLOBAL_RECONNECT_WAIT_MAX then
      global_reconnect_wait.active = false
      stop_run(g, "等待断线重连超时，已自动停止", false, ctx)
      report(ctx, "idle", "等待断线重连超时，已自动停止")
      return
    else
      if elapsed >= global_reconnect_wait.next_poll_at then
        global_reconnect_wait.next_poll_at = elapsed + GLOBAL_RECONNECT_POLL_GAP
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
          local wr_ok = (type(ctx.world_ready) == "function") and (ctx.world_ready() == true) or refresh_world(g)
          if wr_ok and (gr.success_count > global_reconnect_wait.base_success_count or (elapsed - global_reconnect_wait.started_at) >= 3.0) then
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
  local need_dismiss = run.active or ((run.upkeep_drain_until or 0) > elapsed)
  if need_dismiss and helper_ready and elapsed >= next_popup_dismiss then
    next_popup_dismiss = elapsed + POPUP_DISMISS_GAP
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
          global_reconnect_wait.started_at = elapsed
          global_reconnect_wait.next_poll_at = elapsed + GLOBAL_RECONNECT_POLL_GAP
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
    if pending_action ~= "" or elapsed >= next_ready_check then
      cached_world_ready = ctx.world_ready() == true
      next_ready_check = elapsed + (run.active and READY_GAP_ACTIVE or READY_GAP_IDLE)
    end
    if not cached_world_ready then
      -- 若小玉全局自动重连正在执行，立即转入协同等待，不计入离开大世界宽限超时
      if run.active and helper_ready then
        local gr = read_global_reconnect()
        if gr and gr.active then
          global_reconnect_wait.active = true
          global_reconnect_wait.started_at = elapsed
          global_reconnect_wait.next_poll_at = elapsed + GLOBAL_RECONNECT_POLL_GAP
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
      local down = hotkey_pressed(ctx, opts.hk_toggle)
      if down and not key_down_toggle then
        opts = read_opts(ctx)
        cached_opts = opts
        next_opts = elapsed + OPTS_GAP
        if run.active then
          stop_run(g, "快捷键已停止", opts.keep_one_hp, ctx)
        elseif ensure_bridge(g) and refresh_world(g) then
          start_run(g, opts, false, false, false, ctx)
        end
      end
      key_down_toggle = down
    end
    if opts.hk_once.vk > 0 then
      local down = hotkey_pressed(ctx, opts.hk_once)
      if down and not key_down_once then
        opts = read_opts(ctx)
        cached_opts = opts
        next_opts = elapsed + OPTS_GAP
        if ensure_bridge(g) and refresh_world(g) then
          start_run(g, opts, true, false, false, ctx)
        end
      end
      key_down_once = down
    end
    if opts.hk_hp.vk > 0 then
      local down = hotkey_pressed(ctx, opts.hk_hp)
      if down and not key_down_hp then
        opts = read_opts(ctx)
        cached_opts = opts
        next_opts = elapsed + OPTS_GAP
        if ensure_bridge(g) then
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
    if gmode == "timed" and (run.grind_started_at or 0) > 0 and (elapsed - run.grind_started_at) >= (run.grind_stop_sec or 1200) then
      local mins = math.floor(((elapsed - run.grind_started_at) + 30) / 60)
      local sum = string.format("定时刷怪已完成（%d 分钟 · 击杀 %d · 抓捕 %d · 保留 %d）",
        mins, grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0)
      stop_run(g, sum, opts.keep_one_hp, ctx)
      report(ctx, "idle", status_summary())
      sync_daily_progress(ctx)
      return
    elseif gmode == "once" and grind_state and type(grind_state.message) == "string"
      and grind_state.message:find("等待奇波刷新", 1, true)
      and not (grind_state.dual_switch and grind_state.dual_switch.active) then
      local sum = string.format("刷怪完成本轮（击杀 %d · 抓捕 %d · 保留 %d）",
        grind_state.killed or 0, grind_state.caught or 0, grind_state.kept or 0)
      stop_run(g, sum, opts.keep_one_hp, ctx)
      report(ctx, "idle", status_summary())
      sync_daily_progress(ctx)
      return
    end
    if helper_ready and elapsed >= grind_lock_check_at then
      grind_lock_check_at = elapsed + 1.0
      if call_bridge(g, "lock_owner()") ~= "kogyoku.capture" then
        stop_run(g, "已被其他模组接管，已自动停止", opts.keep_one_hp, ctx)
      else
        pcall(refresh_world, g)
      end
    end
    report(ctx, run.active and "running" or "idle", status_summary())
    sync_daily_progress(ctx)
    return
  end

  if elapsed < next_tick and pending_action == "" then
    if kibo_hk and kibo_hk.message and kibo_hk.message ~= "" then
      report(ctx, run.active and "running" or "idle", status_summary())
    end
    return
  end
  if run.active then
    next_tick = elapsed + TICK_GAP
  elseif opts.keep_one_hp then
    next_tick = elapsed + IDLE_KEEP_HP_TICK_GAP
  else
    next_tick = elapsed + IDLE_TICK_GAP
  end

  if not ensure_bridge(g) then
    if run.active then
      handle_world_unready()
    else
      report(ctx, "waiting_bridge", "等待游戏 Lua 环境就绪…")
    end
    return
  end

  local ok_world = refresh_world(g)
  if not ok_world then
    handle_world_unready()
    return
  end
  unready_since = 0
  last_world = world.id
  write_score_recommendation(g, ctx, opts)
  if tp_trace and tp_trace.observe_until then
    local dx, dy, dz = world.x - tp_trace.x, world.y - tp_trace.y, world.z - tp_trace.z
    local offset = math.sqrt(dx * dx + dy * dy + dz * dz)
    if not tp_trace.observed or (not tp_trace.displaced and (world.id ~= tp_trace.world or offset > 25)) then
      ctx.log(string.format("巡回传送诊断 · 实际位置 地图=%d 坐标=(%.2f,%.2f,%.2f) 距目标=%.2f 阶段=%s",
        world.id, world.x, world.y, world.z, offset, run.phase))
      tp_trace.observed = true
      tp_trace.displaced = world.id ~= tp_trace.world or offset > 25
    end
    if elapsed >= tp_trace.observe_until then tp_trace = nil end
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
    refresh_scan(g, ctx, true)
    local sp_cnt, dex_cnt = 0, 0
    for _, m in ipairs(last_monsters) do
      if m.special > 0 then sp_cnt = sp_cnt + 1 end
      if not m.in_dex then dex_cnt = dex_cnt + 1 end
    end
    run.note = string.format("已刷新扫描（共 %d 只 · 特殊 %d · 未图鉴 %d）", #last_monsters, sp_cnt, dex_cnt)
  end

  if run.active and run.mode == "grind" then
    report(ctx, "running", status_summary())
    return
  end

  -- 常驻锁 1 血（KeepOneHp）：巡回运行期提频至 0.20s，待机保持 0.80s
  if opts.keep_one_hp then
    if elapsed >= next_keep_hp then
      next_keep_hp = elapsed + (run.active and KEEP_HP_GAP_ACTIVE or KEEP_HP_GAP)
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
  if not run.active and elapsed >= next_scan then
    next_scan = elapsed + IDLE_SCAN_GAP
    refresh_scan(g, ctx)
  end

  -- 跨模组互斥：若已被采集助手等接管传送锁，则优雅停止
  if run.active and call_bridge(g, "lock_owner()") ~= "kogyoku.capture" then
    stop_run(g, "已被其他模组接管，已自动停止", opts.keep_one_hp, ctx)
  end

  -- 推进巡回/捕捉状态机
  step_run(g, ctx, opts)

  -- 后勤闭环：自动制卡 + 安全自动放生（含停跑后短时排空，确保最后几只奇波不丢单）
  local draining_upkeep = (not run.active) and ((run.upkeep_drain_until or 0) > elapsed)
  if (run.active or draining_upkeep or (run.result_job or 0) > 0) and elapsed >= next_upkeep then
    next_upkeep = elapsed + UPKEEP_GAP
    if run.active and opts.auto_craft then
      local normal_order = planner.effective_card_order(opts.normal_card_priority, opts.normal_ball, false)
      local cid = normal_order[1] or 0
      if cid > 0 then
        call_bridge(g, string.format("craft_card(%d,%d)", cid, opts.craft_target))
      end
    end
    local release_mode = 0
    if run.active then
      release_mode = effective_release_mode(run.mode, opts)
      run.release_mode_snapshot = release_mode
      sync_upkeep_job_policy(run.mode, opts, release_mode)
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
  local prog_max = ((is_boss_clear_tour(run.mode, opts) and run.boss_clear_all) or is_dex_only_tour(run.mode, opts)) and 0 or math.max(1, run.max_passes)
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
  if grind_mods.kibo_session then
    pcall(grind_mods.kibo_session.unload, grind_state, ctx, grind_scene)
  end
  if kibo_hk and grind_mods.kibo_hotkey then
    pcall(grind_mods.kibo_hotkey.reset, kibo_hk, grind_scene)
  end
  if g and helper_ready then
    pcall(call_bridge, g, "tp_cancel()")
    pcall(call_bridge, g, "catch_stop()")
    pcall(call_bridge, g, "clear_hp_locks()")
    pcall(call_bridge, g, 'lock_release("kogyoku.capture")')
    flush_audit(g, ctx)
  end
  results.flush(ctx)
  run.tp_holding = false
  run.active = false
  run.phase = "idle"
  global_reconnect_wait.active = false
  run.reload = nil
  grind_scene = nil
  kibo_hk = nil
  helper_ready = false
  return true
end

return mod
