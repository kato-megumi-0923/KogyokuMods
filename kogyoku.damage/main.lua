-- kogyoku.damage / 倍攻
-- 通过 AzurLuaHost 的原生伤害重放接口，仅重放本机玩家造成的伤害。
local mod = { manages_status = true }

local MAX_COUNT = 20
local DEFAULT_COUNT = 5
local SETTINGS_INTERVAL = 0.25
local RETRY_INTERVAL = 2.0
local STATS_INTERVAL = 0.5

local clock = 0
local settings_in = 0
local stats_in = 0
local retry_at = 0
local desired = { enabled = false, count = DEFAULT_COUNT }
local applied = { key = "", active = false, enabled = false, count = 0 }
local error_text = ""
local last_report = nil
local last_logged_error = nil
local last_repeated = 0

local function read_bool(value)
  if value == true or value == 1 then return true end
  local text = tostring(value or ""):lower()
  return text == "true" or text == "1" or text == "yes"
end

local function clamp_count(value)
  local count = tonumber(value)
  if not count or count ~= count then count = DEFAULT_COUNT end
  count = math.floor(count)
  if count < 1 then count = 1 elseif count > MAX_COUNT then count = MAX_COUNT end
  return count
end

local function read_settings(ctx)
  desired.enabled = read_bool(ctx.setting("enabled", false))
  desired.count = clamp_count(ctx.setting("count", DEFAULT_COUNT))
end

local function desired_key()
  return (desired.enabled and "1" or "0") .. ":" .. tostring(desired.count)
end

local function report(ctx, state, message)
  local key = state .. "|" .. message
  if key == last_report then return end
  last_report = key
  ctx.report(state, message)
end

local function log(ctx, message)
  if type(ctx.log) == "function" then ctx.log(message) end
end

local function log_error(ctx, message)
  if message == last_logged_error then return end
  last_logged_error = message
  log(ctx, message)
end

local function apply_desired(ctx)
  if type(ctx.damage_apply) ~= "function" then
    error_text = "当前运行时缺少倍攻接口（请更新 AzurLuaHost.dll）"
    log_error(ctx, "倍攻：" .. error_text)
    applied.key = desired_key()
    applied.active = false
    applied.enabled = false
    applied.count = desired.count
    return false
  end

  local want = desired.enabled and desired.count > 1
  if not want then
    local ok, err = pcall(ctx.damage_apply, false, desired.count)
    if not ok then log_error(ctx, "倍攻关闭失败：" .. tostring(err)) end
    error_text = ""
    last_logged_error = nil
    applied.key = desired_key()
    applied.active = false
    applied.enabled = desired.enabled
    applied.count = desired.count
    last_repeated = 0
    return true
  end

  local ok, result = pcall(ctx.damage_apply, true, desired.count)
  if not ok then result = "error: " .. tostring(result) end
  result = tostring(result or "")
  if result == "on" then
    error_text = ""
    last_logged_error = nil
    applied.key = desired_key()
    applied.active = true
    applied.enabled = true
    applied.count = desired.count
    last_repeated = 0
    log(ctx, ("倍攻已开启 · 伤害 ×%d"):format(desired.count))
    return true
  end
  if result:sub(1, 6) ~= "error" then result = "error: " .. result end
  local reason = result:gsub("^error:%s*", "")
  if reason == "" then reason = "未知错误" end
  error_text = "倍攻启用失败：" .. reason
  log_error(ctx, error_text)
  applied.active = false
  return false
end

local function refresh_stats(ctx)
  if clock < stats_in then return end
  stats_in = clock + STATS_INTERVAL
  if type(ctx.damage_status) ~= "function" then return end
  local ok, text = pcall(ctx.damage_status)
  if ok and type(text) == "string" then
    last_repeated = tonumber(text:match("repeated=(%d+)")) or last_repeated
  end
end

local function update_status(ctx)
  if type(ctx.damage_apply) ~= "function" then
    report(ctx, "error", "当前运行时缺少倍攻接口（请更新 AzurLuaHost.dll）")
    return
  end
  if not desired.enabled then
    report(ctx, "idle", "待命 · 倍攻未开启")
    return
  end
  if desired.count <= 1 then
    report(ctx, "idle", "待命 · 伤害倍率为 1（原始伤害）")
    return
  end
  if error_text ~= "" and not applied.active then
    report(ctx, "error", error_text)
    return
  end
  if not ctx.world_ready() then
    report(ctx, "waiting_world", ("倍攻 ×%d 已就绪 · 等待进入大世界"):format(desired.count))
    return
  end
  if not applied.active then
    report(ctx, "waiting_world", ("倍攻 ×%d · 正在生效"):format(desired.count))
    return
  end
  refresh_stats(ctx)
  if last_repeated > 0 then
    report(ctx, "active", ("运行中 · 伤害 ×%d · 已重放 %d 次"):format(desired.count, last_repeated))
  else
    report(ctx, "active", ("运行中 · 伤害 ×%d"):format(desired.count))
  end
end

local ok_bm, build_meta = pcall(require, "build_meta")
local BUILD_VERSION = (ok_bm and type(build_meta) == "table" and type(build_meta.full) == "string" and build_meta.full ~= "")
  and build_meta.full or "dev"

function mod.on_start(ctx)
  clock = 0
  if ctx and type(ctx.log) == "function" then
    ctx.log("插件版本：kogyoku.damage " .. BUILD_VERSION)
  end
  settings_in = 0
  stats_in = 0
  retry_at = 0
  error_text = ""
  last_report = nil
  last_logged_error = nil
  last_repeated = 0
  applied = { key = "", active = false, enabled = false, count = 0 }
  read_settings(ctx)
  if type(ctx.damage_apply) == "function" then
    pcall(ctx.damage_apply, false, desired.count)
  end
end

function mod.on_tick(ctx, dt)
  local step = math.min(math.max(tonumber(dt) or 0, 0), 0.5)
  clock = clock + step
  if clock >= settings_in then
    settings_in = clock + SETTINGS_INTERVAL
    read_settings(ctx)
  end
  local key = desired_key()
  if key ~= applied.key then
    local want = desired.enabled and desired.count > 1
    if clock >= retry_at or not want then
      if apply_desired(ctx) then
        retry_at = 0
      else
        retry_at = clock + RETRY_INTERVAL
      end
    end
  end
  update_status(ctx)
end

function mod.on_stop(ctx)
  if type(ctx.damage_apply) == "function" then
    pcall(ctx.damage_apply, false, desired.count)
  end
  applied = { key = "", active = false, enabled = false, count = 0 }
  return true
end

return mod
