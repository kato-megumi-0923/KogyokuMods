-- kogyoku.skillfarm / 奇波技能挂机
-- 只刷奇波图鉴主动技能任务：读取图鉴与小屋闲置奇波，编排 3 槽工作流，
-- 支持日常委托（银光闪闪 Lv1）与日渡尘影（塑流圜影Ⅰ，高速重开）两套方案自动释放奇波技能。
-- 移植自 Cabbird KiboSkillAuto 的刷技能核心，已移除自动捕捉/进化/手孵提示/星结卡等附加功能。

local BRIDGE_SRC = require("game_bridge")
local mod = { manages_status = true }

local OWNER_ID = "kogyoku.skillfarm"
local BRIDGE_VER = 1
local RELOAD_SENTINEL = "__KOGYOKU_SKILLFARM_RELOAD__"
local ACTION_CHECK_GAP = 0.25
local OPTS_GAP = 0.5
local BRIDGE_RETRY_GAP = 0.5
local IDLE_TICK_GAP = 0.5
local REFRESH_GAP_ACTIVE = 0.25
local REFRESH_GAP_IDLE = 0.6
local REPORT_GAP = 1.0

local OWNER_NAMES = {
  ["kogyoku.capture"] = "奇波刷怪星结",
  ["kogyoku.world"] = "大世界探索采集",
  ["kogyoku.gather"] = "大世界采集助手",
  ["kogyoku.teleport"] = "追踪传送",
  ["kogyoku.skillfarm"] = "奇波技能挂机",
}

local PHASE_LABELS = {
  IDLE = "待命",
  SWAP = "换宠",
  ENTER = "进入副本",
  WAIT_IN_DUNGEON = "等待副本加载",
  CAST = "释放奇波技能",
  EXIT = "退出副本",
  WAIT_WORLD = "返回大世界",
  ABYSS_ENTER = "进入日渡尘影",
  ABYSS_WAIT_READY = "等待深渊加载",
  ABYSS_ACTIVATE = "激活战斗",
  ABYSS_CHECK = "核对图鉴进度",
  ABYSS_RETRY = "重新挑战",
  ABYSS_WAIT_RETRY = "等待深渊重置",
  ABYSS_QUIT = "退出深渊",
  ABYSS_WAIT_WORLD = "返回大世界",
}

local lua_mgr = nil
local helper_ready = false
local clock = 0
local next_action_check = 0
local next_opts_check = 0
local next_bridge_retry = 0
local next_status = 0
local next_report = 0
local idle_tick_acc = 0
local last_action_seq = ""
local last_opts_sig = ""
local opts = nil
local config_dirty = true
local want_running = false
local last_log_seq = 0
local last_report_status = ""
local last_report_msg = ""
local last_report_clock = -1
local last_install_log = -100
local state_view = {
  running = false, phase = "IDLE", detail = "",
  runs = 0, casts = 0, stall = 0, batch = "",
  total = 0, done = 0, todo = 0, missing = 0, idle = 0, working = 0,
  last_error = "", abyss_unlocked = false, log_seq = 0, resolved_id = 0,
}

-- ---- 配置读取 ----
local function cfg_str(ctx, key, def)
  local v = ctx.setting(key, def)
  if v == nil then return def or "" end
  return tostring(v)
end

local function cfg_bool(ctx, key, def)
  local v = ctx.setting(key, def)
  if type(v) == "boolean" then return v end
  local s = tostring(v or ""):lower()
  if s == "true" or s == "1" or s == "yes" then return true end
  if s == "false" or s == "0" or s == "no" then return false end
  return def == true
end

local function cfg_num(ctx, key, def, lo, hi)
  local v = tonumber(ctx.setting(key, def)) or def
  if lo and v < lo then v = lo end
  if hi and v > hi then v = hi end
  return v
end

local function read_opts(ctx)
  local mode_raw = cfg_str(ctx, "farm_mode", "daily"):lower()
  local farm_mode = (mode_raw == "abyss" or mode_raw == "1") and 1 or 0
  local enter_raw = cfg_str(ctx, "enter_mode", "auto"):lower()
  local enter_mode = 0
  if enter_raw == "multi" or enter_raw == "1" then enter_mode = 1
  elseif enter_raw == "campaign" or enter_raw == "2" then enter_mode = 2
  elseif enter_raw == "entrust" or enter_raw == "3" then enter_mode = 3 end
  return {
    farm_mode = farm_mode,
    dungeon_keyword = cfg_str(ctx, "dungeon_keyword", "银光闪闪"),
    dungeon_id_override = math.floor(cfg_num(ctx, "dungeon_id_override", 0, 0, 9999999) + 0.5),
    enter_mode = enter_mode,
    exclude_working = cfg_bool(ctx, "exclude_working", true),
    allow_duplicate_species = cfg_bool(ctx, "allow_duplicate_species", true),
    swap_delay = cfg_num(ctx, "swap_delay", 0.35, 0.05, 10.0),
    enter_wait = cfg_num(ctx, "enter_wait", 0.80, 0.10, 20.0),
    cast_delay = cfg_num(ctx, "cast_delay", 0.15, 0.02, 10.0),
    exit_wait = cfg_num(ctx, "exit_wait", 1.00, 0.20, 20.0),
    stall_limit = math.floor(cfg_num(ctx, "stall_limit", 3, 1, 20) + 0.5),
  }
end

local function opts_signature(o)
  return table.concat({
    tostring(o.farm_mode), tostring(o.dungeon_keyword), tostring(o.dungeon_id_override),
    tostring(o.enter_mode), tostring(o.exclude_working), tostring(o.allow_duplicate_species),
    string.format("%.3f", o.swap_delay), string.format("%.3f", o.enter_wait),
    string.format("%.3f", o.cast_delay), string.format("%.3f", o.exit_wait),
    tostring(o.stall_limit),
  }, "\1")
end

local function build_config_cmd(o)
  return string.format(
    "apply_config({farmMode=%d,dungeonKeyword=%q,dungeonIdOverride=%d,enterMode=%d,excludeWorking=%s,allowDuplicateSpecies=%s,swapDelay=%.3f,enterWait=%.3f,castDelay=%.3f,exitWait=%.3f,stallLimit=%d})",
    o.farm_mode, o.dungeon_keyword, o.dungeon_id_override, o.enter_mode,
    tostring(o.exclude_working == true), tostring(o.allow_duplicate_species == true),
    o.swap_delay, o.enter_wait, o.cast_delay, o.exit_wait, o.stall_limit)
end

-- ---- 游戏 xLua 桥接 ----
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
    lua_mgr = lua_mgr or g.find("Lens.Framework.Managers", "LuaManager")
    config_dirty = true
    want_running = false
    last_log_seq = 0
    idle_tick_acc = 0
    next_status = 0
    return true
  end
  helper_ready = false
  return false
end

local function ensure_bridge(g)
  if helper_ready then return true end
  return install_bridge(g)
end

local function call_bridge(g, expr)
  if not helper_ready and not install_bridge(g) then return nil end
  local code = 'local M=package.loaded["__kogyoku_skillfarm"]; if not M or M._ver~=' .. BRIDGE_VER
    .. ' then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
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

-- ---- 状态汇报 ----
local function report_raw(ctx, status, msg)
  if type(ctx.report) == "function" then pcall(ctx.report, status, msg) end
end

local function split_pipe(s)
  local out = {}
  for p in (s .. "|"):gmatch("([^|]*)|") do out[#out + 1] = p end
  return out
end

local function flush_logs(ctx, g)
  local logs = call_bridge(g, "get_logs_since(" .. tostring(last_log_seq) .. ")")
  if type(logs) ~= "string" or logs == "" then return end
  for line in logs:gmatch("[^\r\n]+") do
    local seq_s, text = line:match("^(%d+)\t(.*)$")
    if seq_s then
      local seq = tonumber(seq_s) or last_log_seq
      if seq > last_log_seq then last_log_seq = seq end
      if type(ctx.log) == "function" then pcall(ctx.log, text) end
    elseif type(ctx.log) == "function" then
      pcall(ctx.log, line)
    end
  end
end

local function refresh_status(ctx, g, force)
  local raw = call_bridge(g, "get_status_pack()")
  if type(raw) ~= "string" or raw == "" then return false end
  local f = split_pipe(raw)
  if #f < 17 then return false end
  local v = state_view
  v.running = (f[1] == "1")
  v.phase = f[2]
  v.detail = f[3]
  v.runs = tonumber(f[4]) or 0
  v.casts = tonumber(f[5]) or 0
  v.stall = tonumber(f[6]) or 0
  v.batch = f[7]
  v.total = tonumber(f[8]) or 0
  v.done = tonumber(f[9]) or 0
  v.todo = tonumber(f[10]) or 0
  v.missing = tonumber(f[11]) or 0
  v.idle = tonumber(f[12]) or 0
  v.working = tonumber(f[13]) or 0
  v.last_error = f[14]
  v.abyss_unlocked = (f[15] == "1")
  v.log_seq = tonumber(f[16]) or 0
  v.resolved_id = tonumber(f[17]) or 0
  want_running = v.running

  if v.log_seq > last_log_seq then
    flush_logs(ctx, g)
  elseif v.log_seq < last_log_seq then
    last_log_seq = 0
  end

  local status, msg
  if v.running then
    status = "running"
    local label = PHASE_LABELS[v.phase] or v.phase
    local detail = (v.detail ~= "" and v.detail ~= v.phase) and ("：" .. v.detail) or ""
    msg = string.format("%s%s · 完成%d轮 · 施放%d次", label, detail, v.runs, v.casts)
    if v.batch ~= "" then msg = msg .. " · " .. v.batch end
    if v.stall > 0 and opts then msg = msg .. string.format(" · 停滞%d/%d", v.stall, opts.stall_limit) end
  else
    status = "idle"
    if v.last_error ~= "" then
      msg = "错误：" .. v.last_error
    elseif v.detail ~= "" and v.detail ~= "空闲" then
      msg = v.detail
      if v.total > 0 then
        msg = msg .. string.format(" · 图鉴%d（满%d/待刷%d/缺闲置%d）", v.total, v.done, v.todo, v.missing)
      end
    else
      msg = string.format("待命 · 图鉴%d（满%d/待刷%d/缺闲置%d）· 小屋闲置%d/打工%d",
        v.total, v.done, v.todo, v.missing, v.idle, v.working)
    end
  end

  if force or msg ~= last_report_msg or status ~= last_report_status or clock - last_report_clock >= REPORT_GAP then
    last_report_msg = msg
    last_report_status = status
    last_report_clock = clock
    report_raw(ctx, status, msg)
  end
  return true
end

local function handle_action(ctx, g, act)
  if act == "start" then
    if opts then
      call_bridge(g, build_config_cmd(opts))
      config_dirty = false
    end
    local res = tostring(call_bridge(g, "start_farm()") or "")
    if res == "started" or res == "already_running" then
      want_running = true
      idle_tick_acc = 0
      if type(ctx.log) == "function" then
        pcall(ctx.log, res == "started" and "已开始刷奇波技能" or "任务已经在运行中")
      end
    elseif res:match("^busy:") then
      local owner = res:match("^busy:(.+)$") or ""
      if type(ctx.log) == "function" then
        pcall(ctx.log, string.format("启动被拦截：%s正在运行，请先停止后再试", OWNER_NAMES[owner] or owner))
      end
    else
      local reasons = {
        abyss_locked = "日渡尘影（塑流圜影Ⅰ）尚未解锁，请先推进主线或切换日常委托方案",
        no_work = "没有可自动刷的奇波（均已满 50 或无闲置奇波）",
        scan_failed = "扫描图鉴与奇波失败，请进入大世界后重试",
        in_abyss = "当前仍在深渊内，请先退出深渊再启动日常委托挂机",
        no_dungeon = "未找到目标副本 ID，请在高级设置里填写 dungeonId",
        error = "启动异常，请查看日志",
      }
      if type(ctx.log) == "function" then
        pcall(ctx.log, "启动失败：" .. (reasons[res] or res))
      end
    end
    refresh_status(ctx, g, true)
  elseif act == "stop" then
    pcall(call_bridge, g, string.format("stop_farm(%q)", "用户手动停止"))
    want_running = false
    if type(ctx.log) == "function" then pcall(ctx.log, "已请求停止") end
    refresh_status(ctx, g, true)
  elseif act == "scan" then
    local res = tostring(call_bridge(g, "scan_farm()") or "")
    if res ~= "ok" and type(ctx.log) == "function" then
      pcall(ctx.log, "刷新排班失败：" .. res)
    end
    refresh_status(ctx, g, true)
  end
end

local ok_bm, build_meta = pcall(require, "build_meta")
local BUILD_VERSION = (ok_bm and type(build_meta) == "table" and type(build_meta.full) == "string" and build_meta.full ~= "")
  and build_meta.full or "dev"

function mod.on_start(ctx)
  lua_mgr = nil
  if ctx and type(ctx.log) == "function" then
    ctx.log("插件版本：kogyoku.skillfarm " .. BUILD_VERSION)
  end
  helper_ready = false
  clock = 0
  next_action_check = 0
  next_opts_check = 0
  next_bridge_retry = 0
  next_status = 0
  next_report = 0
  idle_tick_acc = 0
  last_action_seq = cfg_str(ctx, "revision", "") .. ":" .. cfg_str(ctx, "action", "")
  last_opts_sig = ""
  opts = read_opts(ctx)
  last_opts_sig = opts_signature(opts)
  config_dirty = true
  want_running = false
  last_log_seq = 0
  last_report_status = ""
  last_report_msg = ""
  last_report_clock = -1
  last_install_log = -100
  state_view.running = false
  state_view.phase = "IDLE"
  state_view.detail = ""
  state_view.last_error = ""
  state_view.batch = ""
  state_view.total = 0
  state_view.done = 0
  state_view.todo = 0
  state_view.missing = 0
  state_view.idle = 0
  state_view.working = 0
  report_raw(ctx, "starting", "等待游戏 Lua 环境就绪…")
  return true
end

function mod.on_tick(ctx, dt)
  local step = math.min(math.max(tonumber(dt) or 0, 0), 0.5)
  clock = clock + step
  local g = ctx and ctx.game
  if not g then return end

  -- 动作按钮：按 revision + action 边沿触发，避免读取历史残留动作
  local pending_action = ""
  if clock >= next_action_check then
    next_action_check = clock + ACTION_CHECK_GAP
    local rev = cfg_str(ctx, "revision", "")
    if rev ~= "" then
      local act = cfg_str(ctx, "action", "")
      local seq = rev .. ":" .. act
      if act ~= "" and seq ~= last_action_seq then
        last_action_seq = seq
        pending_action = act
      end
    end
  end

  -- 配置读取：每 0.5s 或动作触发时检查一次，变化后推送给游戏侧
  if clock >= next_opts_check or pending_action ~= "" then
    next_opts_check = clock + OPTS_GAP
    local o = read_opts(ctx)
    local sig = opts_signature(o)
    if sig ~= last_opts_sig then
      last_opts_sig = sig
      opts = o
      config_dirty = true
    end
  end

  -- 游戏 Lua 环境尚未就绪时降频重试
  if not helper_ready then
    if clock >= next_bridge_retry then
      next_bridge_retry = clock + BRIDGE_RETRY_GAP
      if not ensure_bridge(g) then
        if pending_action ~= "" and type(ctx.log) == "function" then
          pcall(ctx.log, "游戏 Lua 环境尚未就绪，请进入大世界后重试")
        end
        if clock - last_install_log >= 10.0 then
          last_install_log = clock
          report_raw(ctx, "waiting", "等待游戏 Lua 环境就绪…")
        end
        return
      end
      if type(ctx.log) == "function" then pcall(ctx.log, "游戏侧刷技能模块已就绪") end
    else
      return
    end
  end

  if config_dirty and opts then
    config_dirty = false
    call_bridge(g, build_config_cmd(opts))
  end

  if pending_action ~= "" then
    handle_action(ctx, g, pending_action)
  end

  if want_running then
    call_bridge(g, string.format("tick_farm(%.4f)", step))
  else
    idle_tick_acc = idle_tick_acc + step
    if idle_tick_acc >= IDLE_TICK_GAP then
      local delta = idle_tick_acc
      idle_tick_acc = 0
      call_bridge(g, string.format("tick_farm(%.4f)", delta))
      if clock >= next_status then
        next_status = clock + REFRESH_GAP_IDLE
        refresh_status(ctx, g, false)
      end
    end
  end

  if want_running and clock >= next_status then
    next_status = clock + REFRESH_GAP_ACTIVE
    refresh_status(ctx, g, false)
  end
end

function mod.on_stop(ctx)
  local g = ctx and ctx.game
  if helper_ready and g then
    pcall(call_bridge, g, string.format("stop_farm(%q)", "模组已停用"))
  end
  helper_ready = false
  lua_mgr = nil
  want_running = false
  idle_tick_acc = 0
  last_opts_sig = ""
  if type(ctx.report) == "function" then pcall(ctx.report, "idle", "已停用") end
  return true
end

return mod
